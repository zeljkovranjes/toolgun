// The Weapon Importer (the weapon-importer library's ImportSession and
// WeaponBaker): a weapon file read, analysed, set up and fitted to a
// character's hands, then baked into stock s&box assets. What the library's
// WeaponHold and WeaponViewmodel did at game time is baked where stock
// components can carry it: the weapon follows the character's hold bone as a
// child of its bone object at the solved offset, the support hand reaches
// the weapon through CitizenAnimationHelper's hand IK, and the weapon's own
// arms play an action graph at the camera.
package usecases

import "core:fmt"
import "core:math"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:time"

import weapon "../domain/weapon"
import "../formats/dmx"
import "../formats/fbx"
import "../formats/gltf"
import "../formats/model"
import "../formats/texture"
import "../formats/vmdl"
import "../jsondoc"

Weapon_Timing :: struct {
	stage: string,
	ms:    f64,
}

// One weapon file, read and analysed, with its setup and grip.
Weapon_Session :: struct {
	path:       string,
	asset:      weapon.Weapon_Asset,
	// The file's own materials, as the Rigger exports them.
	materials:  model.Imported_Character,
	// Scene material index (as the mesh's triangles name it) to its entry in
	// materials.materials, -1 for none.
	source_of:  []int,
	analysis:   ^weapon.Weapon_Analysis,
	setup:      weapon.Weapon_Setup,
	// On the heap: the rig and poses point at its skeleton.
	character:  ^weapon.Character_Data,
	rig:        weapon.Character_Rig,
	has_rig:    bool,
	reference:  weapon.Character_Pose,
	grip:       weapon.Grip_Solution,
	has_grip:   bool,
	// The solve's weapon in the hold bone, solved without the user's
	// offset (so moving the weapon never picks another grip): the seat in
	// the hand (and a drag of the weapon in the window) starts from it.
	solved_in_hold: weapon.XForm,
	// The weapon's move in the hand the seat used: the user's offset, else
	// the stock brought back to the shoulder (weapon_shoulder_offset).
	held_offset:    weapon.XForm,
	// The weapon kept clear of the head and body: its surface's samples, the
	// poses of the character's clips it is judged in besides the hold (the
	// bake's, in the space of the bone it hangs from), and its worst gap.
	body_points:  []weapon.Vec3,
	frames:       []weapon.Hold_Frame,
	body_gap:     weapon.Body_Gap,
	has_body_gap: bool,
	// The grips the solve chooses from besides the procedural fit: the
	// file's own arms' (ImportSession.OwnGrips), ranked above the rest.
	grips:      weapon.Grip_Backend,
	holds:      [dynamic]Weapon_Hold_Score,
	checks:     []weapon.Check_Result,
	timings:    [dynamic]Weapon_Timing,
	// The eye the analysis picks for the viewmodel (the file's camera or
	// the automatic pick), kept beside the setup's placement.
	eye_auto:        weapon.XForm,
	eye_auto_source: string,
	has_eye:         bool,
	// The first-person arms added to a gun whose file has none, nil without
	// them, and why they could not be.
	arms:            ^weapon.First_Person_Arms,
	arms_error:      string,
	// Where attachments go on the gun, and the models of the setup's list.
	mounts:          weapon.Attach_Mounts,
	attachments:     []Weapon_Attachment,
	// Its other looks, one for each skin of the setup.
	skins:           []Weapon_Skin,
	// The weapon's own third-person clips and what each plays, or why not.
	character_clips: []Weapon_Character_Clip,
	// A VMDL source's material remaps (its FBX material to its .vmat): the
	// bake keeps the model's own materials.
	vmdl_remaps:     []vmdl.Material_Remap,
}

Weapon_Hold_Score :: struct {
	hold:  int,
	score: f32,
}

Weapon_Open_Request :: struct {
	path:      string,
	character: weapon.Character_Kind,
	// A setup to start from (<name>.weapon.json); "" for none. setup_text
	// is one already read (the window's edits), taken over setup.
	setup:     string,
	setup_text: string,
	// Overrides; nil keeps what the analysis finds.
	type:      Maybe(weapon.Weapon_Type),
	hold_type: Maybe(int),
	name:      string,
	// The first-person eye placed by hand (canonical inches, angles in
	// degrees) and its field of view; nil keeps the setup's or the pick.
	eye_position: Maybe(weapon.Vec3),
	eye_angles:   Maybe(weapon.Vec3),
	eye_fov:      Maybe(f32),
	// Drop a hand placement and use the automatic pick again.
	eye_reset:    bool,
	// The weapon moved and turned in the hand (inches; pitch, yaw, roll in
	// degrees; in the weapon's space), and each hand's contact on the weapon
	// placed by hand (inches, weapon space); nil keeps the setup's.
	offset:        Maybe(weapon.Vec3),
	offset_angles: Maybe(weapon.Vec3),
	hand_right:    Maybe(weapon.Vec3),
	hand_left:     Maybe(weapon.Vec3),
	// Drop the offset and the hands placed by hand.
	grip_reset:    bool,
	// First-person arms on a gun that has none; nil keeps the setup's (on).
	arms:          Maybe(bool),
	// Stats set by hand, over the setup's; stats_reset first drops those.
	stats:         weapon.Weapon_Stats,
	stats_set:     bit_set[weapon.Weapon_Stat],
	stats_reset:   bool,
	// Its pictures and its spawn menu category, over the setup's; a category
	// of "" follows the type again.
	thumbnail:     Maybe(weapon.Thumbnail),
	thumbnail_views: [weapon.Thumbnail_Kind]string,
	thumbnail_image: Maybe(string),
	category:      Maybe(string),
	// Its own third-person clips, over the setup's: files is the list where
	// use is Files.
	// Its attachments, replacing the setup's, and settings of them
	// (weapon.attachments_set).
	attachments:     Maybe([]weapon.Attachment),
	attachments_set: string,
	// What is heard for an action, what is seen, where the casings come out,
	// what a thrown one does, and its looks, over the setup's; nil keeps those.
	sounds:          [weapon.Sound_Action]Maybe(weapon.Sound_Choice),
	effects:         [weapon.Effect_Kind]Maybe(weapon.Effect),
	eject:           Maybe(weapon.Vec3),
	eject_auto:      bool,
	throw_kind:      Maybe(weapon.Throw_Kind),
	throw_auto:      bool,
	skins:           Maybe([]weapon.Skin),
	character_files_use: Maybe(weapon.Character_Files),
	character_files: []string,
	// A project (and folder under Assets) whose earlier bake's setup is
	// read when setup is "", so a re-import keeps its choices.
	project:      string,
	folder:       string,
	// The quick grip only (the window's first preview).
	fast:      bool,
	// The stock third-person style, set by hand (nil: the one the weapon suggests).
	stock_style: Maybe(weapon.Stock_Style),
	// The weapon's size set by hand: a scale, or the length it gets (in);
	// scale_auto goes back to the automatic size. Saved in the setup apart
	// from its orientation. scale_fit chooses what the automatic size is
	// measured against (nil keeps the setup's; real-world by default).
	scale:       Maybe(f32),
	length:      Maybe(f32),
	scale_auto:  bool,
	scale_fit:   Maybe(weapon.Scale_Fit),
}

@(private = "file")
lap :: proc(session: ^Weapon_Session, stage: string, start: ^time.Tick) {
	now := time.tick_now()
	append(&session.timings, Weapon_Timing{stage, time.duration_milliseconds(time.tick_diff(start^, now))})
	start^ = now
}

// Reads a weapon file (FBX, GLB, glTF, or an s&box model's VMDL source) into
// s&box model space. animation_files false leaves out the animation-only
// files beside an FBX (a VMDL names its own).
weapon_read :: proc(s: Services, path: string, allocator := context.allocator, animation_files := true) -> (session: Weapon_Session, error: string) {
	context.allocator = allocator
	if strings.to_lower(filepath.ext(path), context.temp_allocator) == ".vmdl" {
		return weapon_read_vmdl(s, path, allocator)
	}
	session.path = strings.clone(path)
	session.timings = make([dynamic]Weapon_Timing)
	data, ok := s.files.read_file(path, context.allocator)
	if !ok {
		return session, fmt.aprintf("Cannot read %s.", path)
	}
	input := weapon.Scene_Input {
		name = weapon.safe_name(path),
		path = path,
	}
	source: []model.Source_Material
	embedded: []model.Embedded_Texture
	switch strings.to_lower(filepath.ext(path), context.temp_allocator) {
	case ".fbx":
		r, e := fbx.read_weapon(data)
		if e != "" {
			return session, e
		}
		input.kind = .Fbx
		input.scene, input.clips = r.scene, r.clips
		a := r.axes
		input.space = weapon.space_of(a.up, a.up_sign, a.front, a.front_sign, a.coord, a.coord_sign, weapon.CM_TO_INCH)
		cameras := make([]weapon.Scene_Camera, len(r.cameras))
		for c, i in r.cameras {
			cameras[i] = {c.name, c.look, c.up, c.fov}
		}
		input.cameras = cameras
		source, embedded = r.materials, r.embedded
		session.source_of = r.material_source
	case ".glb", ".gltf":
		folder := Folder_Loader{s, filepath.dir(path)}
		r, e := gltf.read_weapon(data, path, {load_relative, &folder})
		if e != "" {
			return session, e
		}
		input.kind = .Gltf
		input.scene, input.clips = r.scene, r.clips
		input.space = weapon.space_gltf()
		source, embedded = r.materials, r.embedded
		session.source_of = make([]int, len(r.scene.materials))
		for &m, i in session.source_of {
			m = i < len(source) ? i : -1
		}
	case:
		return session, fmt.aprintf("%s is not a weapon file toolgun reads (FBX, GLB, glTF or VMDL).", filepath.base(path))
	}
	infos := make([]weapon.Material_Info, len(input.scene.materials))
	for m, k in input.scene.materials {
		info := weapon.MATERIAL_DEFAULT
		info.name = m.name
		info.base_color = m.base_color
		if k < len(session.source_of) && session.source_of[k] >= 0 {
			sm := source[session.source_of[k]]
			info.name = sm.name != "" ? sm.name : m.name
			info.roughness = sm.roughness_factor
			info.metalness = sm.metallic_factor
			info.translucent = sm.translucent
			info.double_sided = sm.double_sided
			if sm.color_texture != "" {
				info.base_color_texture = weapon.texture_from_file(sm.color_texture)
			}
			if sm.normal_texture != "" {
				info.normal_texture = weapon.texture_from_file(sm.normal_texture)
			}
		}
		infos[k] = info
	}
	input.materials = infos
	asset, asset_error := weapon.asset_from_scene(input)
	if asset_error != "" {
		return session, asset_error
	}
	session.asset = asset
	// Materials with no texture and no colour of their own (exporters leave a
	// flat grey or white; the CC0 P90's have neither, nor UVs) take a colour
	// from their names as their .vmat's tint: they drew white. A texture
	// found for them later (beside the file, a texture set) still wins.
	for m, k in session.asset.mesh.materials {
		if !weapon.material_is_blank(m) || k >= len(session.source_of) || session.source_of[k] < 0 || session.source_of[k] >= len(source) {
			continue
		}
		if sm := &source[session.source_of[k]]; sm.color_texture == "" {
			guess := weapon.material_by_name(m)
			sm.color_factor = guess.base_color.xyz
			sm.roughness_factor, sm.metallic_factor = guess.roughness, guess.metalness
		}
	}
	if input.kind == .Fbx && animation_files {
		weapon_merge_animation_files(s, &session.asset, path)
	}
	session.materials = {
		name              = input.name,
		source_path       = strings.clone(path),
		materials         = source,
		embedded_textures = embedded,
	}
	weapon_match_texture_sets(s, &session)
	return session, ""
}

// An existing s&box model as the weapon (VmdlReader): the first FBX mesh
// file its source renders, read as an FBX weapon, and the clips its AnimFiles
// name, under the model's sequence names. Paths resolve from the folders
// above the model (its project's Assets) and, inside the install, every
// addon's Assets.
@(private = "file")
weapon_read_vmdl :: proc(s: Services, path: string, allocator := context.allocator) -> (session: Weapon_Session, error: string) {
	text, ok := s.files.read_file(path, context.temp_allocator)
	if !ok {
		return session, fmt.aprintf("Cannot read %s.", path)
	}
	roots := content_roots(s, path, "")
	content := Content{s, roots}
	doc, doc_error := vmdl.read(string(text), {load_prefab, &content}, context.temp_allocator)
	if doc_error != "" {
		return session, fmt.aprintf("%s: %s", filepath.base(path), doc_error)
	}
	mesh := ""
	for m in doc.meshes {
		if file := resolve(s, roots, m.filename); file != "" && strings.to_lower(filepath.ext(file), context.temp_allocator) == ".fbx" {
			mesh = file
			break
		}
	}
	if mesh == "" {
		names := make([dynamic]string, context.temp_allocator)
		for m in doc.meshes {
			append(&names, m.filename)
		}
		return session, fmt.aprintf("%s renders no FBX mesh file toolgun can find (%s).", filepath.base(path), len(names) > 0 ? strings.join(names[:], ", ", context.temp_allocator) : "no mesh")
	}
	session, error = weapon_read(s, mesh, allocator, false)
	if error != "" {
		return
	}
	session.path = strings.clone(path, allocator)
	session.asset.name = weapon.safe_name(path, allocator)
	clips := make([dynamic]weapon.Clip, 0, len(session.asset.clips) + len(doc.animations), allocator)
	append(&clips, ..session.asset.clips)
	taken := make(map[string]bool, 64, context.temp_allocator)
	for c in clips {
		taken[strings.to_lower(c.name, context.temp_allocator)] = true
	}
	files := 0
	for anim in doc.animations {
		file := resolve(s, roots, anim.source)
		key := strings.to_lower(anim.name, context.temp_allocator)
		if file == "" || taken[key] || s.files.same(file, mesh) || strings.to_lower(filepath.ext(file), context.temp_allocator) != ".fbx" {
			continue
		}
		data, read_ok := s.files.read_file(file, context.temp_allocator)
		if !read_ok || len(data) > weapon.ANIMATION_FILE_MAX_BYTES {
			continue
		}
		r, e := fbx.read_weapon(data, context.temp_allocator)
		if e != "" {
			continue
		}
		a := r.axes
		input := weapon.Scene_Input {
			// Its arms' meshes beside the motion are the model's own.
			scene = {skeleton = r.scene.skeleton},
			clips = r.clips,
			space = weapon.space_of(a.up, a.up_sign, a.front, a.front_sign, a.coord, a.coord_sign, weapon.CM_TO_INCH),
		}
		added, belongs := weapon.clips_from_animation_file(session.asset.skeleton, input, anim.name, allocator)
		if !belongs || len(added) == 0 {
			continue
		}
		c := added[clamp(anim.take, 0, len(added) - 1)]
		c.name = strings.clone(anim.name, allocator)
		append(&clips, c)
		taken[key] = true
		files += 1
	}
	session.asset.clips = clips[:]
	remaps := make([]vmdl.Material_Remap, len(doc.material_remaps), allocator)
	for r, i in doc.material_remaps {
		remaps[i] = {strings.clone(r.from, allocator), strings.clone(r.to, allocator)}
	}
	session.vmdl_remaps = remaps
	append(&session.asset.notes, fmt.aprintf("Read from the s&box model %s: %s and %d animation files it names.", filepath.base(path), filepath.base(mesh), files, allocator = allocator))
	return
}

// The clips of animation-only FBX files beside an FBX weapon, in its folder
// and two levels below, added to it (AnimationFiles.Merge): files with
// geometry, files of another skeleton and clips named like one it has are
// left out.
weapon_merge_animation_files :: proc(s: Services, asset: ^weapon.Weapon_Asset, path: string) {
	if len(asset.skeleton.bones) < 2 {
		return
	}
	dir := filepath.dir(path)
	stem := filepath.stem(path)
	candidates := make([dynamic]string, context.temp_allocator)
	collect :: proc(s: Services, folder: string, depth: int, out: ^[dynamic]string) {
		entries, ok := s.files.list_directory(folder, context.temp_allocator)
		if !ok {
			return
		}
		slice.sort_by(entries, proc(a, b: Entry) -> bool {return strings.to_lower(a.name, context.temp_allocator) < strings.to_lower(b.name, context.temp_allocator)})
		for e in entries {
			if e.kind == .File && strings.to_lower(filepath.ext(e.name), context.temp_allocator) == ".fbx" {
				joined, _ := filepath.join({folder, e.name}, context.temp_allocator)
				append(out, joined)
			}
		}
		if depth == 0 {
			return
		}
		for e in entries {
			if e.kind == .Directory {
				joined, _ := filepath.join({folder, e.name}, context.temp_allocator)
				collect(s, joined, depth - 1, out)
			}
		}
	}
	collect(s, dir, 2, &candidates)
	clips := make([dynamic]weapon.Clip, 0, len(asset.clips))
	append(&clips, ..asset.clips)
	names := make(map[string]bool, 16, context.temp_allocator)
	for c in asset.clips {
		names[strings.to_lower(c.name, context.temp_allocator)] = true
	}
	used := make([dynamic]string, context.temp_allocator)
	read := 0
	for file in candidates {
		if read >= weapon.ANIMATION_FILES_MAX {
			break
		}
		if s.files.same(file, path) || !weapon.looks_like_animation_of(stem, dir, file) {
			continue
		}
		data, ok := s.files.read_file(file, context.temp_allocator)
		if !ok || len(data) > weapon.ANIMATION_FILE_MAX_BYTES {
			continue
		}
		r, e := fbx.read_weapon(data, context.temp_allocator)
		if e != "" {
			continue
		}
		a := r.axes
		input := weapon.Scene_Input {
			scene = r.scene,
			clips = r.clips,
			space = weapon.space_of(a.up, a.up_sign, a.front, a.front_sign, a.coord, a.coord_sign, weapon.CM_TO_INCH),
		}
		added, belongs := weapon.clips_from_animation_file(asset.skeleton, input, weapon.animation_clip_name(stem, filepath.stem(file)))
		if !belongs {
			continue
		}
		read += 1
		any := false
		for c in added {
			key := strings.to_lower(c.name, context.temp_allocator)
			if names[key] {
				continue
			}
			names[key] = true
			append(&clips, c)
			any = true
		}
		if any {
			rel, _ := filepath.rel(dir, file, context.temp_allocator)
			append(&used, rel)
		}
	}
	if len(used) == 0 {
		return
	}
	// Files beside the weapon have no folder ("" from filepath.dir): the
	// note named them "in /".
	folder_of :: proc(rel: string) -> string {
		d := filepath.dir(rel)
		return d == "" ? "." : d
	}
	folder := folder_of(used[0])
	for u in used {
		if folder_of(u) != folder {
			folder = "."
		}
	}
	added := len(clips) - len(asset.clips)
	where_ := folder != "." ? fmt.tprintf(" in %s%c", folder, filepath.SEPARATOR) : ""
	append(&asset.notes, fmt.aprintf("%d animations loaded from %d separate file%s%s.", added, len(used), len(used) == 1 ? "" : "s", where_))
	asset.clips = clips[:]
}

// Where the file's own grips say they come from (ImportSession.OwnGripSource).
OWN_GRIP_SOURCE :: "This weapon's first-person animation"

// The grips a solve chooses from (GripLibraryStore.All): the file's own,
// then the built-in ones, the first of each name kept. toolgun keeps no
// project grip library, so the library's project grips have no place here.
weapon_grip_library :: proc(a: ^weapon.Weapon_Analysis, allocator := context.allocator) -> []weapon.Grip_Preset {
	out := make([dynamic]weapon.Grip_Preset, allocator)
	all := [2][]weapon.Grip_Preset{weapon.grips_extract(a, OWN_GRIP_SOURCE, true, allocator), weapon.builtin_grips(allocator)}
	for list in all {
		next: for p in list {
			for q in out {
				if q.name == p.name {
					continue next
				}
			}
			append(&out, p)
		}
	}
	return out[:]
}

// Whether a bake's setup is of another file than path, which is still there.
@(private = "file")
weapon_of_another_file :: proc(s: Services, setup, path: string) -> bool {
	text, ok := s.files.read_file(setup, context.temp_allocator)
	if !ok {
		return false
	}
	p, _, parsed := weapon.setup_from_json(string(text), context.temp_allocator)
	return parsed && p.source != "" && s.files.kind(p.source) == .File && !s.files.same(p.source, path)
}

// The folder under Assets a weapon is baked into: weapons/<name>, or the one
// typed. Where that holds another weapon it gets one of its own inside, as
// the names of their animations, materials and skins can be the same.
@(private = "file")
weapon_bake_folder :: proc(s: Services, assets, typed, name, source: string) -> string {
	if typed == "" {
		return asset_output_folder(s, assets, strings.concatenate({"weapons/", name}, context.temp_allocator))
	}
	folder := asset_output_folder(s, assets, forward(typed))
	path := join({assets, folder}, context.temp_allocator)
	own := join({path, strings.concatenate({name, ".weapon.json"}, context.temp_allocator)}, context.temp_allocator)
	if s.files.kind(own) == .File && !weapon_of_another_file(s, own, source) {
		return folder
	}
	entries, _ := s.files.list_directory(path, context.temp_allocator)
	for e in entries {
		if e.kind == .File && strings.has_suffix(e.name, ".weapon.json") {
			return asset_output_folder(s, assets, strings.concatenate({folder, "/", name}, context.temp_allocator))
		}
	}
	return folder
}

// Reads, analyses, sets up and fits a weapon to the character's hands
// (ImportSession.Load, PrepareCharacter and ResolveGrip). The session is on
// the heap: its analysis and rig point into it.
weapon_open :: proc(s: Services, request: Weapon_Open_Request, allocator := context.allocator) -> (session: ^Weapon_Session, error: string) {
	context.allocator = allocator
	start := time.tick_now()
	session = new(Weapon_Session)
	session^, error = weapon_read(s, request.path)
	if error != "" {
		return
	}
	lap(session, "read", &start)
	// The character first: the size fitted to it measures its hands.
	session.character = new(weapon.Character_Data)
	session.character^, error = weapon.character_load(request.character)
	if error != "" {
		return
	}
	previous: Maybe(weapon.Weapon_Setup)
	options: weapon.Analyze_Options
	setup_path := request.setup
	// An earlier bake's setup in the project: read when setup is "", so a
	// re-import keeps its choices.
	earlier := ""
	numbered := request.name
	if request.project != "" {
		project := s.files.absolute_path(request.project, context.temp_allocator)
		if strings.has_suffix(strings.to_lower(project, context.temp_allocator), ".sbproj") {
			project = filepath.dir(project)
		}
		assets := join({project, "Assets"}, context.temp_allocator)
		own := weapon.safe_name(request.path, context.temp_allocator)
		for i := 1;; i += 1 {
			name := weapon.engine_sequence(numbered != "" ? numbered : own)
			folder := weapon_bake_folder(s, assets, request.folder, name, session.asset.source_path)
			earlier = join({assets, folder, strings.concatenate({name, ".weapon.json"}, context.temp_allocator)}, context.temp_allocator)
			if s.files.kind(earlier) != .File {
				earlier = ""
				break
			}
			// Another weapon whose file has the same name keeps its own.
			if request.name != "" || setup_path != "" || !weapon_of_another_file(s, earlier, session.asset.source_path) {
				break
			}
			numbered = fmt.tprintf("%s_%d", own, i + 1)
		}
		if setup_path == "" {
			setup_path = earlier
		}
	}
	setup_text := request.setup_text
	if setup_text == "" && setup_path != "" {
		text, ok := s.files.read_file(setup_path, context.temp_allocator)
		if !ok {
			return session, fmt.aprintf("Cannot read %s.", setup_path)
		}
		setup_text = string(text)
	}
	if setup_text != "" {
		p, e, parsed := weapon.setup_from_json(setup_text)
		if !parsed {
			return session, fmt.aprintf("%s: %s", setup_path != "" ? setup_path : "the setup", e)
		}
		if p.orientation_manual {
			options.rotation = p.model_rotation
			options.scale = p.scale
		}
		if p.scale_manual {
			options.scale = p.scale
		}
		// Read in the pose the setup was made in: every placement it and the
		// earlier bake hold (the weapon in the hand, the hands, the eye) is
		// in that pose's space, and a second character's bake rewrites the
		// shared model in it.
		options.reference_clip, options.reference_frame = p.reference_clip, p.reference_frame
		previous = p
	}
	fit := weapon.Scale_Fit.Real_World
	if p, had := previous.?; had {
		fit = p.scale_fit
	}
	if f, chosen := request.scale_fit.?; chosen {
		fit = f
	}
	if fit == .Character {
		options.fit = weapon.character_hand_fit(session.character)
		options.fit_reason = fmt.aprintf("the %s's hands", request.character == .Citizen ? "Citizen" : "Human")
	}
	manual := false
	if p, had := previous.?; had {
		manual = p.scale_manual && !request.scale_auto
	}
	if request.scale_auto {
		options.scale = nil
	}
	if v, ok := request.scale.?; ok {
		options.scale, manual = v, true
	} else if l, has_length := request.length.?; has_length {
		options.scale, options.length, manual = nil, l, true
	}
	// Both characters share the weapon's model: a size fitted to one
	// character's hands stays when the other is baked into the same folder.
	if fit == .Character && earlier != "" && !manual {
		if text, ok := s.files.read_file(earlier, context.temp_allocator); ok {
			if q, _, parsed := weapon.setup_from_json(string(text), context.temp_allocator); parsed && q.character != "" && q.character != weapon.CHARACTER_NAMES[request.character] {
				options.scale = q.scale
				options.scale_reason = fmt.aprintf("fitted to the %s's hands; its model is shared with that bake", q.character)
			}
		}
	}
	session.analysis = weapon.analyze(&session.asset, options)
	weapon_scale_request(session, request, &previous, fit)
	session.grips.presets = weapon_grip_library(session.analysis)
	lap(session, "analyse", &start)
	if t, ok := request.type.?; ok {
		p := previous.? or_else weapon.setup_default()
		p.type, p.type_manual = t, true
		previous = p
	}
	if h, ok := request.hold_type.?; ok {
		p := previous.? or_else weapon.setup_default()
		p.hold_type, p.hold_type_manual = h, true
		previous = p
	}
	if st, ok := request.stock_style.?; ok {
		p := previous.? or_else weapon.setup_default()
		p.stock_style, p.stock_style_manual = st, true
		previous = p
	}
	if numbered != "" {
		p := previous.? or_else weapon.setup_default()
		p.name = strings.clone(numbered)
		previous = p
	}
	if kind, ok := request.throw_kind.?; ok {
		p := previous.? or_else weapon.setup_default()
		p.throw_kind, p.throw_manual = kind, true
		previous = p
	} else if p, had := previous.?; had && (request.throw_auto || request.eject_auto) {
		p.throw_manual &&= !request.throw_auto
		if e, has := &p.eject.?; has && request.eject_auto {
			e.manual = false
		}
		previous = p
	}
	// The stock animations installed in the project play for the actions the
	// weapon's style covers (StockThirdPerson.Apply).
	session.setup = weapon.auto_setup(session.analysis, previous, weapon_stock_sequences(s, request.project, context.temp_allocator))
	session.setup.character = weapon.CHARACTER_NAMES[request.character]
	if on, ok := request.arms.?; ok {
		session.setup.export_first_person = on
	}
	if request.stats_reset {
		session.setup.stats_set = {}
	}
	for stat in request.stats_set {
		weapon.stat_set(&session.setup, stat, request.stats[stat])
	}
	if thumbnail, ok := request.thumbnail.?; ok {
		session.setup.thumbnail = thumbnail
		session.setup.thumbnail.image = strings.clone(thumbnail.image)
	}
	if image, ok := request.thumbnail_image.?; ok {
		session.setup.thumbnail.image = image == "" ? "" : s.files.absolute_path(image, context.allocator)
	}
	for text, kind in request.thumbnail_views {
		if text != "" {
			_ = weapon.thumbnail_parse(text, &session.setup.thumbnail.views[kind])
		}
	}
	if category, ok := request.category.?; ok {
		session.setup.category = weapon.category_clean(category)
	}
	if use, ok := request.character_files_use.?; ok {
		session.setup.character_files_use = use
		if use == .Files {
			session.setup.character_files = make([dynamic]string)
			for file in request.character_files {
				append(&session.setup.character_files, s.files.absolute_path(strings.trim_space(file), context.allocator))
			}
		}
	}
	if list, ok := request.attachments.?; ok {
		session.setup.attachments = make([dynamic]weapon.Attachment)
		for part in list {
			part := part
			if _, made := weapon.attach_made(part.source); !made {
				part.source = s.files.absolute_path(part.source, context.allocator)
			}
			append(&session.setup.attachments, part)
		}
	}
	if request.attachments_set != "" {
		if problem := weapon.attachments_set(session.setup.attachments[:], request.attachments_set); problem != "" {
			return session, strings.clone(problem)
		}
	}
	for &part in session.setup.attachments {
		for file in ([4]^string{&part.sound, &part.look.image, &part.lens_file, &part.night.image}) {
			if file^ != "" {
				file^ = s.files.absolute_path(file^, context.allocator)
			}
		}
	}
	for choice, action in request.sounds {
		if given, ok := choice.?; ok {
			files := make([dynamic]string)
			for file in given.files {
				append(&files, s.files.absolute_path(file, context.allocator))
			}
			session.setup.sounds[action] = {given.use, files}
		}
	}
	for effect, kind in request.effects {
		if given, ok := effect.?; ok {
			// A path that is no file here is one under Assets.
			prefab := s.files.kind(given.prefab) == .File ? s.files.absolute_path(given.prefab, context.allocator) : strings.clone(given.prefab)
			session.setup.effects[kind] = {given.use, prefab}
		}
	}
	if at, ok := request.eject.?; ok {
		weapon.eject_set(&session.setup, session.analysis, at)
	}
	if list, ok := request.skins.?; ok {
		session.setup.skins = make([dynamic]weapon.Skin)
		for skin in list {
			skin := skin
			if skin.source != "" {
				skin.source = s.files.absolute_path(skin.source, context.allocator)
			}
			append(&session.setup.skins, skin)
		}
	}
	weapon_apply_grip_request(session, request)
	lap(session, "set up", &start)
	weapon_find_character_clips(s, session)
	lap(session, "character clips", &start)
	weapon_finish_open(s, session, request, &start)
	return session, ""
}

// The bones the baked models keep whatever they carry, and the clips a
// reload plays.
@(private = "file")
weapon_kept :: proc(setup: ^weapon.Weapon_Setup) -> (bones, reloads: []string) {
	keep := make([dynamic]string, context.temp_allocator)
	if m, ok := setup.muzzle.?; ok {
		append(&keep, m.bone)
	}
	if e, ok := setup.eject.?; ok {
		append(&keep, e.bone)
	}
	for p in setup.parts {
		append(&keep, p.bone)
	}
	for _, track in setup.contacts {
		for k in track.keys {
			append(&keep, k.follow)
		}
	}
	clips := make([dynamic]string, context.temp_allocator)
	for role in ([]weapon.Animation_Role{.Reload, .Tactical_Reload, .Empty_Reload, .Reload_Start, .Reload_Insert, .Reload_End}) {
		if binding, ok := setup.weapon_animations[role]; ok {
			append(&clips, binding.clip)
			append(&clips, ..binding.variants[:])
		}
	}
	return keep[:], clips[:]
}

// s&box's first-person arms put on a gun whose file has none, its hands at
// the grips the setup holds.
@(private = "file")
weapon_add_arms :: proc(session: ^Weapon_Session) {
	setup := &session.setup
	if !weapon.first_person_arms_wanted(session.analysis, setup) {
		return
	}
	primary, support, ok := grip_inputs(session)
	if !ok {
		session.arms_error = "no grip was found for the firing hand"
		return
	}
	backend := weapon.Grip_Backend{presets = session.grips.presets, right = setup.primary.preset}
	if sup, has := setup.support.?; has {
		backend.left = sup.preset
	}
	keep, reloads := weapon_kept(setup)
	arms, error := weapon.first_person_arms_build(session.analysis, setup, primary, support, &backend, keep, reloads)
	if error != "" {
		session.arms_error = error
		return
	}
	session.arms = arms
}

// The viewmodel's eye: picked from the file's arms or the added ones, or
// placed by hand (the request's, else the setup's).
@(private = "file")
weapon_place_eye :: proc(session: ^Weapon_Session, request: Weapon_Open_Request) {
	if session.arms != nil {
		session.eye_auto, session.eye_auto_source, session.has_eye = session.arms.rig.eye, session.arms.rig.eye_source, true
	} else if session.analysis.arm_count > 0 {
		session.eye_auto, session.eye_auto_source, _ = weapon.first_person_eye(session.analysis)
		session.has_eye = true
	}
	if request.eye_reset {
		session.setup.eye_manual = false
	}
	if p, ok := request.eye_position.?; ok {
		if !session.setup.eye_manual {
			session.setup.eye_angles = weapon.eye_angles(session.eye_auto.rot)
		}
		session.setup.eye_position, session.setup.eye_manual = p, true
	}
	if p, ok := request.eye_angles.?; ok {
		if !session.setup.eye_manual {
			session.setup.eye_position = session.eye_auto.pos
		}
		session.setup.eye_angles, session.setup.eye_manual = p, true
	}
	if f, ok := request.eye_fov.?; ok {
		session.setup.eye_fov = f
	}
	if !session.setup.eye_manual && session.has_eye {
		session.setup.eye_position = session.eye_auto.pos
		session.setup.eye_angles = weapon.eye_angles(session.eye_auto.rot)
	}
}

// The weapon's offset in the hand and the hands placed by hand, from the
// request (the CLI's --offset, --offset-angles, --hand-r, --hand-l and
// --grip-auto); they stay in the setup until reset.
weapon_apply_grip_request :: proc(session: ^Weapon_Session, request: Weapon_Open_Request) {
	s := &session.setup
	if request.grip_reset {
		s.ik.weapon_offset = weapon.XFORM_IDENTITY
		s.primary.manual, s.primary.pose = false, nil
		if a, ok := weapon.primary_grip(session.analysis, s).?; ok {
			s.primary.contact, s.primary.normal, s.primary.axis = a.surface.contact, a.surface.normal, a.surface.axis
		}
		if sup, has := &s.support.?; has {
			sup.manual, sup.pose = false, nil
			if a, ok := session.analysis.support.?; ok {
				sup.contact, sup.normal, sup.axis = a.surface.contact, a.surface.normal, a.surface.axis
			}
		}
	}
	if p, ok := request.offset.?; ok {
		s.ik.weapon_offset.pos = p
	}
	if a, ok := request.offset_angles.?; ok {
		s.ik.weapon_offset.rot = weapon.eye_rotation(a)
	}
	if p, ok := request.hand_right.?; ok {
		s.primary.contact, s.primary.manual, s.primary.pose = p, true, nil
	}
	if p, ok := request.hand_left.?; ok {
		if sup, has := &s.support.?; has {
			sup.contact, sup.manual, sup.pose = p, true, nil
		}
	}
}

// The size asked for kept in the setup (it outlives this read), and the
// placements made by hand at the old size moved with the weapon.
@(private = "file")
weapon_scale_request :: proc(session: ^Weapon_Session, request: Weapon_Open_Request, previous: ^Maybe(weapon.Weapon_Setup), fit: weapon.Scale_Fit) {
	_, has_scale := request.scale.?
	_, has_length := request.length.?
	p, had := previous.?
	if !had {
		if !has_scale && !has_length && fit == .Real_World {
			return
		}
		p = weapon.setup_default()
	}
	if has_scale || has_length {
		p.scale_manual = true
	} else if request.scale_auto {
		p.scale_manual = false
	}
	p.scale_fit = fit
	if had && p.scale > 1e-6 {
		if ratio := session.analysis.scale / p.scale; abs(ratio - 1) > 1e-4 {
			weapon.setup_rescale(&p, ratio)
		}
	}
	previous^ = p
}

@(private = "file")
weapon_finish_open :: proc(s: Services, session: ^Weapon_Session, request: Weapon_Open_Request, start: ^time.Tick) {
	session.rig, session.has_rig = weapon.character_rig_from(&session.character.skeleton, request.character == .Citizen)
	if session.has_rig {
		weapon_choose_hold(session)
		session.reference = weapon.character_hold_pose(session.character, weapon.effective_hold_type(&session.setup))
		weapon_solve(session, request.fast)
	}
	lap(session, "grip", start)
	weapon_add_arms(session)
	weapon_place_eye(session, request)
	weapon_attachments_load(s, session)
	weapon_skins_load(s, session)
	lap(session, "first-person arms", start)
	session.checks = weapon.validate({setup = &session.setup, analysis = session.analysis, grip = session.has_grip ? &session.grip : nil})
}

// The eye the viewmodel is baked for: the setup's hand placement, else the
// analysis's pick; with its field of view and where it comes from.
weapon_eye :: proc(session: ^Weapon_Session) -> (eye: weapon.XForm, fov: f32, source: string) {
	s := &session.setup
	fov = s.eye_fov > 1 ? s.eye_fov : weapon.EYE_DEFAULT_FOV
	if s.eye_manual {
		return {s.eye_position, weapon.eye_rotation(s.eye_angles)}, fov, "the placement set by hand"
	}
	return session.eye_auto, fov, session.eye_auto_source
}

@(private = "file")
grip_options :: proc(session: ^Weapon_Session, fast: bool) -> weapon.Grip_Options {
	o := weapon.GRIP_OPTIONS_DEFAULT
	o.use_support_hand = session.setup.use_support_hand
	o.index_on_trigger = session.setup.index_on_trigger
	o.wrist_preference = session.setup.ik.wrist_preference
	o.fast = fast
	o.keep_support = session.setup.stock_style == .Melee2H || session.setup.stock_style == .Polearm || session.setup.stock_style == .CarryTwoHanded
	o.shoulder = weapon_shoulder_fit(session)
	o.body = session.character.kind
	o.frames = session.frames
	session.grips.right = session.setup.primary.preset
	session.grips.left = ""
	if sup, has := session.setup.support.?; has {
		session.grips.left = sup.preset
	}
	o.backend = &session.grips
	if p, ok := session.setup.primary.pose.?; ok && session.setup.primary.manual {
		o.right_override = weapon.hand_pose_setup_to_pose(p)
	}
	if sup, has := session.setup.support.?; has && sup.manual {
		if p, ok := sup.pose.?; ok {
			o.left_override = weapon.hand_pose_setup_to_pose(p)
		}
	}
	return o
}

@(private = "file")
grip_inputs :: proc(session: ^Weapon_Session) -> (primary: weapon.Grip_Candidate, support: Maybe(weapon.Grip_Candidate), ok: bool) {
	a := session.analysis
	primary, ok = weapon.grip_candidate_of(a, session.setup.primary)
	if !ok {
		primary, ok = weapon.primary_grip(a, &session.setup).?
	}
	if !ok {
		return
	}
	if sup, has := session.setup.support.?; has && session.setup.use_support_hand {
		if c, found := weapon.grip_candidate_of(a, sup); found {
			support = c
		}
	}
	return primary, support, true
}

// The hold animations that suit the weapon tried with a quick grip each,
// judged by how well the hands fit; the best wins unless the user chose
// (ImportSession.ChooseHoldAsync).
weapon_choose_hold :: proc(session: ^Weapon_Session) {
	clear(&session.holds)
	candidates := weapon.candidate_holds(session.setup.type, weapon.analysis_length(session.analysis))
	if session.setup.hold_type_manual || len(candidates) < 2 {
		return
	}
	primary, support, ok := grip_inputs(session)
	if !ok {
		return
	}
	options := grip_options(session, true)
	// Judged on how the hold pose itself fits both hands: a support hand
	// kept for the clips would count its shortfall against every hold.
	options.keep_support = false
	for hold in candidates {
		pose := weapon.character_hold_pose(session.character, hold, context.temp_allocator)
		solution := weapon.grip_solve(session.analysis, primary, support, &session.rig, &pose, options, context.temp_allocator)
		score := weapon.grip_fit_score(&solution) + (hold == candidates[0] ? 0.5 : 0)
		append(&session.holds, Weapon_Hold_Score{hold, score})
	}
	slice.sort_by(session.holds[:], proc(a, b: Weapon_Hold_Score) -> bool {return a.score > b.score})
	best := session.holds[0].hold
	session.setup.hold_type = best == weapon.type_hold_type(session.setup.type) ? -1 : best
}

// Whether a third-person clip plays the weapon's hold, not the character's
// own graph.
@(private)
weapon_has_clips :: proc(setup: ^weapon.Weapon_Setup) -> bool {
	idle, has := setup.third_person[.Idle]
	return has && idle.source == .Sequence && idle.sequence != ""
}

@(private = "file")
weapon_holds_by_clip :: proc(session: ^Weapon_Session) -> bool {
	for clip in session.character_clips {
		if clip.role == .Idle && clip.reason == "" {
			return true
		}
	}
	return weapon_has_clips(&session.setup)
}

// Fits the hands to the weapon on the reference pose and plans the support
// hand over the reloads (ImportSession.ResolveGripAsync).
weapon_solve :: proc(session: ^Weapon_Session, fast := false) {
	session.has_grip = false
	primary, support, ok := grip_inputs(session)
	if !ok || !session.has_rig {
		return
	}
	options := grip_options(session, fast)
	session.grip = weapon.grip_solve(session.analysis, primary, support, &session.rig, &session.reference, options)
	if session.setup.type == .Melee && session.grip.left != nil && !session.grip.left_reach.reached && !weapon_holds_by_clip(session) {
		// The character's own hold and swings keep the left arm away from
		// the handle (the Human's, by 5 in, across its face): one hand.
		options.use_support_hand, options.keep_support = false, false
		session.grip = weapon.grip_solve(session.analysis, primary, nil, &session.rig, &session.reference, options)
		append(&session.grip.notes, "The left arm cannot reach the handle in the character's own melee pose, so one hand holds it. The stock animations hold it with both.")
	}
	session.body_points = weapon.weapon_samples(session.analysis)
	session.solved_in_hold = session.grip.weapon_in_hold
	session.has_grip = true
	weapon_seat_in_hand(session)
	plan := weapon.plan_action_contacts(session.analysis, &session.setup, &session.rig, &session.grip, nil, options)
	weapon.apply_action_contacts(&session.setup, &plan)
	session.setup.baked = weapon_baked_grip(session)
}

// Both hands at a long handle, for a motion that brings the arms there: the
// character's own melee pose does not.
@(private)
weapon_solve_both :: proc(session: ^Weapon_Session) {
	if !session.has_grip || session.grip.left != nil {
		return
	}
	primary, support, ok := grip_inputs(session)
	if !ok || support == nil {
		return
	}
	options := grip_options(session, false)
	options.keep_support = true
	session.grip = weapon.grip_solve(session.analysis, primary, support, &session.rig, &session.reference, options)
	weapon_seat_in_hand(session)
}

// Whether the user moved or turned the weapon in the hand (Grip page,
// --offset, --offset-angles).
weapon_offset_moved :: proc(offset: weapon.XForm) -> bool {
	return weapon.length(offset.pos) > 0.01 || weapon.q_angle_between(weapon.QUAT_IDENTITY, offset.rot) > math.to_radians(f32(0.1))
}

// The game moves the firing hand by its animation (the weapon rides its
// hold bone, so a right-hand IK to a target on the weapon would chase
// itself): the solve's weapon, placed for a hand its IK turns, floats
// beside the animated hand (remington: 6.6 in). So the weapon keeps the
// solve's aim and is moved until its grip sits in the animated wrist; the
// firing hand keeps its animated turn and only closes its fingers, and the
// support hand reaches the weapon as CitizenAnimationHelper's IK does in
// game. The user's offset then moves and turns the weapon from there and
// the firing hand follows it by IK, which the bake drives in game with a
// right-hand target on the chest (character_prefab). Cheap: a drag of the
// weapon in the window calls it every frame.
weapon_seat_in_hand :: proc(session: ^Weapon_Session) {
	g := &session.grip
	c := &session.rig
	offset := session.setup.ik.weapon_offset
	world := weapon.pose_world_of(&session.reference)
	aim := weapon.compose(world[c.hold_bone], session.solved_in_hold).rot
	seated := weapon.XForm{world[c.right.hand].pos - weapon.rotate(aim, g.right.wrist.pos), aim}
	if !weapon_offset_moved(offset) {
		offset = weapon_shoulder_offset(session, world, seated)
		// Out of the head and body: a firearm moved the shortest way (to
		// the right, forward or down) until it clears them, the hands
		// following. The RPG7's tube ran through the Citizen's jaw and the
		// P90's stock sat inside its shoulder.
		if weapon.is_firearm(session.setup.type) && len(session.body_points) > 0 {
			if body, ok := weapon.body_capsules(session.character.kind, &session.character.skeleton, world); ok {
				at := weapon.compose(seated, offset)
				if move, _ := weapon.clear_move(session.body_points, at, body, c.forward, c.up); weapon.length(move) > 0 {
					offset = weapon.to_local(seated, {at.pos + move, at.rot})
				}
			}
		}
	}
	session.held_offset = offset
	held := weapon.compose(seated, offset)
	if len(g.posed.locals) == len(session.reference.locals) {
		copy(g.posed.locals, session.reference.locals)
		g.posed.skeleton, g.posed.dirty = session.reference.skeleton, true
	} else {
		g.posed = weapon.pose_clone(&session.reference)
	}
	follow: f32 = weapon_offset_moved(offset) ? 1 : 0
	g.right_reach, g.left_reach, g.right_correction, g.left_correction = weapon.grip_apply_pose(&g.posed, c, weapon.to_local(world[c.hold_bone], held), &g.right, g.left, follow, 1)
	weapon.arm_ik_apply_fingers(&g.posed, &c.right, &g.right, 1)
	// The weapon in the hold bone as the hand now holds it.
	g.weapon_in_hold = weapon.to_local(weapon.pose_world_of(&g.posed)[c.hold_bone], held)
	g.right_bend = weapon.wrist_bend(&g.posed, &c.right)
	if _, ok := g.left.?; ok && c.has_left {
		g.left_bend = weapon.wrist_bend(&g.posed, &c.left)
	}
	// How far the weapon stays from the head and body, in the hold and in
	// the clips' frames.
	session.has_body_gap = false
	if len(session.body_points) > 0 {
		posed := weapon.pose_world_of(&g.posed)
		if frames := weapon.judged_frames(session.character.kind, c, posed, session.frames); len(frames) > 0 {
			session.body_gap = weapon.frames_gap(session.body_points, weapon.to_local(posed[weapon.hang_bone(c)], held), frames)
			session.has_body_gap = true
		}
	}
}

// How the weapon comes to the shoulder as it is held, unless the user
// moved it in the hand: a launcher on top of it, a compact SMG into its
// pocket.
@(private = "file")
weapon_shoulder_fit :: proc(session: ^Weapon_Session) -> weapon.Shoulder_Fit {
	if weapon_offset_moved(session.setup.ik.weapon_offset) {
		return .None
	}
	#partial switch session.setup.type {
	case .Launcher:
		return .Launcher
	case .Smg:
		if weapon.analysis_length(session.analysis) < weapon.COMPACT_SMG {
			return .Pocket
		}
	}
	return .None
}

// The weapon's move in the hand that brings it to the shoulder, the hands
// following: a launcher onto it and a compact SMG into its pocket
// (weapon.shoulder_move); a shouldered weapon whose stock stops short of
// the shoulder in the holdtype's pose moved back along its bore until the
// stock meets it. Pistols and others stay where the hand holds them, as
// does a stock already at the shoulder.
@(private = "file")
weapon_shoulder_offset :: proc(session: ^Weapon_Session, world: []weapon.XForm, seated: weapon.XForm) -> weapon.XForm {
	a := session.analysis
	if fit := weapon_shoulder_fit(session); fit != .None {
		move := weapon.shoulder_move(a, &session.rig, world, seated, fit)
		if weapon.length(move) <= 1 {
			return weapon.XFORM_IDENTITY
		}
		return {weapon.rotate(weapon.conj(seated.rot), move), weapon.QUAT_IDENTITY}
	}
	#partial switch session.setup.type {
	case .Rifle, .Smg, .Shotgun, .Sniper:
		shoulder := world[session.rig.right.upper_arm].pos
		butt := weapon.transform_point(seated, weapon.Vec3{a.weapon_bounds.min.x, a.bore_start.y, a.bore_start.z})
		ahead := weapon.dot(butt - shoulder, weapon.rotate(seated.rot, weapon.UNIT_X)) - weapon.SHOULDER_POCKET
		if ahead <= 1 {
			return weapon.XFORM_IDENTITY
		}
		return {weapon.Vec3{-ahead, 0, 0}, weapon.QUAT_IDENTITY}
	}
	return weapon.XFORM_IDENTITY
}

// The weapon moved or turned in the hand by a drag in the window: seated
// again at once, without a new solve; the read that follows the drag
// solves and plans the support hand again.
weapon_reseat :: proc(session: ^Weapon_Session, offset: weapon.XForm) {
	if !session.has_grip {
		return
	}
	session.setup.ik.weapon_offset = offset
	weapon_seat_in_hand(session)
}

// Where the bake puts the firing hand's IK target when the user moved the
// weapon: a bone above the arm that the arm's IK leaves where it is (the
// chest, above the clavicle), so the target never chases the hand.
weapon_right_anchor :: proc(session: ^Weapon_Session) -> int {
	s := session.rig.right.skeleton
	b := s.bones[session.rig.right.upper_arm].parent
	if b >= 0 && s.bones[b].parent >= 0 {
		b = s.bones[b].parent
	}
	return b
}

// The solved grip as the bake consumes it (ImportSession.Bake).
weapon_baked_grip :: proc(session: ^Weapon_Session) -> weapon.Baked_Grip {
	g := &session.grip
	c := &session.rig
	s := c.right.skeleton
	baked := weapon.Baked_Grip {
		character      = strings.clone(session.character.model),
		hold_bone      = strings.clone(s.bones[c.hold_bone].name),
		weapon_in_hold = g.weapon_in_hold,
		right_hand     = g.right.wrist,
		quality        = fmt.aprintf("%v", weapon.quality_score(g.right_quality)),
		right_fingers  = make([dynamic]weapon.Finger_Rotation),
		left_fingers   = make([dynamic]weapon.Finger_Rotation),
	}
	world := weapon.pose_world_of(&g.posed)
	weapon_world := weapon.compose(world[c.hold_bone], g.weapon_in_hold)
	baked.right_elbow = weapon.to_local(weapon_world, world[c.right.lower_arm]).pos
	if l, ok := g.left.?; ok {
		baked.left_hand = l.wrist
		if c.has_left {
			baked.left_elbow = weapon.to_local(weapon_world, world[c.left.lower_arm]).pos
		}
	}
	fingers :: proc(rig: ^weapon.Hand_Rig, pose: ^weapon.Hand_Pose, into: ^[dynamic]weapon.Finger_Rotation) {
		for &f in rig.fingers {
			for j in 0 ..< len(f.joints) {
				append(into, weapon.Finger_Rotation{strings.clone(rig.skeleton.bones[f.joints[j]].name), weapon.pose_local_rotation(pose, rig, &f, j)})
			}
		}
	}
	fingers(&c.right, &g.right, &baked.right_fingers)
	if l, ok := &g.left.?; ok && c.has_left {
		fingers(&c.left, l, &baked.left_fingers)
	}
	weapon.baked_settled_on(&baked, session.setup.baked)
	return baked
}

// ---- the bake ----------------------------------------------------------------------------------

Weapon_Bake_Request :: struct {
	// The project folder (holding Assets) or its .sbproj.
	project: string,
	// Under Assets; "" for weapons/<name>.
	folder:  string,
	dry_run: bool,
	// The s&box install: the character's model and graph the third-person
	// animations are added to ("" leaves the character its own).
	engine:  string,
}

Weapon_Bake_Result :: struct {
	folder:         string,
	model:          string,
	graph:          string,
	prefab:         string,
	character_prefab: string,
	// The character playing the weapon's third-person animations (its model
	// and graph), "" when it plays its own; the retargeted clips' model.
	body:           string,
	body_graph:     string,
	clips_model:    string,
	fp_model:       string,
	fp_graph:       string,
	fp_prefab:      string,
	// The weapon with its stats, as a player picks it up and uses it, and
	// the ammunition a gun's spare rounds are; "" for an item.
	weapon_prefab:  string,
	// What a throwable throws, "" for the rest.
	thrown:         string,
	ammo:           string,
	// The spawn menu's entry for it, with its category, and its icon.
	entry:          string,
	icon:           string,
	setup:          string,
	sequences:      []string,
	fp_sequences:   []string,
	files:          []string,
	notes:          [dynamic]string,
	timings:        [dynamic]Weapon_Timing,
}

// The roles the action graph plays, as its slots.
weapon_role_slot :: proc(role: weapon.Animation_Role) -> (slot: vmdl.Weapon_Slot, ok: bool) {
	#partial switch role {
	case .Idle: return .Idle, true
	case .Fire: return .Fire, true
	case .Fire_Empty: return .Fire_Last, true
	case .Reload, .Tactical_Reload: return .Reload, true
	case .Empty_Reload: return .Reload_Empty, true
	case .Draw: return .Deploy, true
	case .Holster: return .Holster, true
	case .Inspect: return .Inspect, true
	case .Sprint: return .Sprint, true
	case .Walk: return .Walk, true
	case .Ads: return .Ads_In, true
	case .Ads_Out: return .Ads_Out, true
	case .Ads_Idle: return .Ads_Idle, true
	case .Reload_Start: return .Reload_Start, true
	case .Reload_Insert: return .Reload_Insert, true
	case .Reload_End: return .Reload_End, true
	case .Ads_Fire: return .Fire_Ads, true
	case .Melee: return .Melee, true
	case .Bolt: return .Bolt, true
	case .Attack2: return .Attack2, true
	case .Block_Start: return .Block_Start, true
	case .Block: return .Block, true
	case .Block_End: return .Block_End, true
	case .Use: return .Use, true
	case .Use_Start: return .Use_Start, true
	case .Use_Loop: return .Use_Loop, true
	case .Use_End: return .Use_End, true
	case .Throw: return .Throw, true
	}
	return .Idle, false
}

@(private)
Bake :: struct {
	s:        Services,
	session:  ^Weapon_Session,
	assets:   string,
	folder:   string,
	name:     string,
	files:    Arm_Files,
	result:   ^Weapon_Bake_Result,
	vmats:    map[int]string,
	// The sound events of its actions, "" for none, and its looks.
	sounds:   [weapon.Sound_Action]string,
	skins:    []vmdl.Weapon_Model_Skin,
}

@(private)
put_text :: proc(b: ^Bake, relative, text: string) {
	arm_put_text(&b.files, join({b.assets, relative}), text)
}

@(private)
put_bytes :: proc(b: ^Bake, relative: string, data: []byte) {
	arm_put(&b.files, join({b.assets, relative}), data)
}

@(private)
to_model_xform :: proc(x: weapon.XForm) -> model.Transform {
	return {x.pos, quaternion(w = x.rot.w, x = x.rot.x, y = x.rot.y, z = x.rot.z), {1, 1, 1}}
}

@(private)
export_skeleton_of :: proc(s: ^weapon.Skeleton) -> model.Skeleton {
	bones := make([]model.Bone, len(s.bones), context.temp_allocator)
	for b, i in s.bones {
		bones[i] = {name = weapon.engine_bone(b.name, context.temp_allocator), parent = b.parent, rest = to_model_xform(b.rest)}
	}
	return {bones = bones, up_axis = .Z, unit_meters = 0.0254, unit_stated = true}
}

@(private = "file")
export_clip_of :: proc(c: weapon.Clip, name: string) -> model.Clip {
	frames := weapon.frame_count(c)
	n := c.bones
	out := model.Clip {
		name         = name,
		fps          = c.fps > 0 ? c.fps : 30,
		frames       = frames,
		bone_count   = n,
		translations = make([][3]f32, frames * n, context.temp_allocator),
		rotations    = make([]quaternion128, frames * n, context.temp_allocator),
		scales       = make([][3]f32, frames * n, context.temp_allocator),
	}
	for x, i in c.frames {
		out.translations[i] = x.pos
		out.rotations[i] = quaternion(w = x.rot.w, x = x.rot.x, y = x.rot.y, z = x.rot.z)
		out.scales[i] = {1, 1, 1}
	}
	return out
}

// The asset's triangles as one DMX mesh: a vertex per distinct corner
// (position, normal, UV), one face set per material, faces named by .vmat.
@(private)
mesh_dmx :: proc(b: ^Bake, asset: ^weapon.Weapon_Asset, triangles: []int, name: string) -> []byte {
	m := asset.mesh
	Key :: struct {
		vertex: i32,
		normal: [3]f32,
		uv:     [2]f32,
	}
	index := make(map[Key]u32, len(triangles) * 2, context.temp_allocator)
	positions := make([dynamic][3]f32, context.temp_allocator)
	normals := make([dynamic][3]f32, context.temp_allocator)
	uvs := make([dynamic][2]f32, context.temp_allocator)
	joints := make([dynamic][4]u16, context.temp_allocator)
	weights := make([dynamic][4]f32, context.temp_allocator)
	// Triangles by material, in first-use order.
	order := make([dynamic]int, context.temp_allocator)
	by_material := make(map[int][dynamic]int, 8, context.temp_allocator)
	for t in triangles {
		mat := int(m.triangle_material[t])
		if !(mat in by_material) {
			append(&order, mat)
			by_material[mat] = make([dynamic]int, context.temp_allocator)
		}
		append(&by_material[mat], t)
	}
	indices := make([dynamic]u32, 0, len(triangles) * 3, context.temp_allocator)
	parts := make([dynamic]model.Mesh_Part, context.temp_allocator)
	names := make([dynamic]string, context.temp_allocator)
	for mat in order {
		first := len(indices)
		for t in by_material[mat] {
			for k in 0 ..< 3 {
				c := t * 3 + k
				v := m.indices[c]
				key := Key{vertex = v}
				if m.corner_normals != nil {
					key.normal = m.corner_normals[c]
				}
				if m.corner_uvs != nil {
					key.uv = m.corner_uvs[c]
				}
				at, found := index[key]
				if !found {
					at = u32(len(positions))
					index[key] = at
					append(&positions, m.positions[v])
					append(&normals, key.normal)
					append(&uvs, key.uv)
					j: [4]u16
					w: [4]f32 = {1, 0, 0, 0}
					if m.joints != nil && m.weights != nil {
						for x in 0 ..< 4 {
							j[x] = u16(max(0, m.joints[v][x]))
						}
						w = m.weights[v]
					} else {
						j[0] = u16(max(0, m.vertex_bone[v]))
					}
					append(&joints, j)
					append(&weights, w)
				}
				append(&indices, at)
			}
		}
		append(&parts, model.Mesh_Part{first, len(indices) - first, len(names)})
		source := mat < len(b.session.source_of) ? b.session.source_of[mat] : -1
		vmat, has := b.vmats[source]
		append(&names, has ? vmat : "materials/default.vmat")
	}
	mesh := model.Mesh {
		name      = name,
		positions = positions[:],
		normals   = m.corner_normals != nil ? normals[:] : nil,
		uvs       = m.corner_uvs != nil ? uvs[:] : nil,
		joints    = joints[:],
		weights   = weights[:],
		indices   = indices[:],
		parts     = parts[:],
	}
	return dmx.write_model(export_skeleton_of(&asset.skeleton), {mesh}, names[:], name, .Auto, context.temp_allocator, 1)
}

// The clips the setup uses, each once, as animation DMX files and model
// entries with the setup's events (a variant carries its role's events).
// A setup without an idle clip also gets a looping rest clip: the last
// frame of its fire clip (else deploy, else the reload's end), held, for
// the action graph to rest on; its sequence comes back as `rest`.
@(private = "file")
clip_entries :: proc(b: ^Bake, asset: ^weapon.Weapon_Asset, prefix: string, sequences: ^[dynamic]string, animations: map[weapon.Animation_Role]weapon.Animation_Binding, model_events: []weapon.Weapon_Event) -> (entries: []vmdl.Weapon_Model_Anim, rest: string) {
	used := make([dynamic]string, context.temp_allocator)
	for role in weapon.ROLES_ALL {
		binding, ok := animations[role]
		if !ok {
			continue
		}
		for c in ([]string{binding.clip}) {
			if c != "" && !slice.contains(used[:], c) {
				append(&used, c)
			}
		}
		for v in binding.variants {
			if v != "" && !slice.contains(used[:], v) {
				append(&used, v)
			}
		}
	}
	skeleton := export_skeleton_of(&asset.skeleton)
	out := make([dynamic]vmdl.Weapon_Model_Anim, context.temp_allocator)
	for clip_name in used {
		clip := weapon.find_clip(asset, clip_name)
		if clip == nil || weapon.frame_count(clip^) == 0 {
			append(&b.result.notes, fmt.aprintf("Clip '%s' is missing and was skipped.", clip_name))
			continue
		}
		sequence := weapon.engine_sequence(clip_name)
		file := strings.concatenate({b.folder, "/generated/", prefix, "anim_", sequence, ".dmx"})
		data := dmx.write_animation(skeleton, export_clip_of(clip^, sequence), sequence, .Auto, nil, {forward_parity = 1}, context.temp_allocator)
		put_bytes(b, file, data)
		roles := make([dynamic]weapon.Animation_Role, context.temp_allocator)
		looping := false
		for role, binding in animations {
			if binding.clip == clip_name {
				append(&roles, role)
				looping ||= weapon.role_loops(role)
			} else if slice.contains(binding.variants[:], clip_name) {
				append(&roles, role)
			}
		}
		events := make([dynamic]vmdl.Weapon_Model_Event, context.temp_allocator)
		for e in model_events {
			if slice.contains(roles[:], e.role) {
				append(&events, vmdl.Weapon_Model_Event{weapon.event_engine_name(e.kind), e.time})
			}
		}
		append(&out, vmdl.Weapon_Model_Anim{sequence, file, looping, weapon.frame_count(clip^), clip.fps, events[:]})
		append(sequences, sequence)
	}
	if idle, has := animations[.Idle]; has && idle.clip != "" {
		return out[:], ""
	}
	for role in ([3]weapon.Animation_Role{.Fire, .Draw, .Reload_End}) {
		binding, has := animations[role]
		clip := has && binding.clip != "" ? weapon.find_clip(asset, binding.clip) : nil
		if clip == nil || weapon.frame_count(clip^) == 0 {
			continue
		}
		last := weapon.frame(clip^, weapon.frame_count(clip^) - 1)
		held := weapon.Clip{name = "rest", fps = clip.fps > 0 ? clip.fps : 30, looping = true, bones = clip.bones, frames = make([]weapon.XForm, 2 * clip.bones, context.temp_allocator)}
		copy(held.frames[:clip.bones], last)
		copy(held.frames[clip.bones:], last)
		rest = strings.concatenate({weapon.engine_sequence(binding.clip, context.temp_allocator), "_rest"})
		file := strings.concatenate({b.folder, "/generated/", prefix, "anim_", rest, ".dmx"})
		put_bytes(b, file, dmx.write_animation(skeleton, export_clip_of(held, rest), rest, .Auto, nil, {forward_parity = 1}, context.temp_allocator))
		append(&out, vmdl.Weapon_Model_Anim{rest, file, true, 2, held.fps, nil})
		append(sequences, rest)
		if prefix == "" {
			append(&b.result.notes, fmt.aprintf("No idle clip: the graph rests on the last frame of %s.", binding.clip))
		}
		break
	}
	return out[:], rest
}

@(private = "file")
graph_clips :: proc(animations: map[weapon.Animation_Role]weapon.Animation_Binding, sequences: []string) -> []vmdl.Action_Graph_Clip {
	out := make([dynamic]vmdl.Action_Graph_Clip, context.temp_allocator)
	for role in weapon.ROLES_ALL {
		binding, ok := animations[role]
		slot, has_slot := weapon_role_slot(role)
		if !ok || !has_slot || binding.clip == "" {
			continue
		}
		sequence := weapon.engine_sequence(binding.clip, context.temp_allocator)
		if !slice.contains(sequences, sequence) {
			continue
		}
		variants := make([dynamic]string, context.temp_allocator)
		for v in binding.variants {
			vs := weapon.engine_sequence(v, context.temp_allocator)
			if v != "" && v != binding.clip && slice.contains(sequences, vs) && !slice.contains(variants[:], vs) {
				append(&variants, vs)
			}
		}
		append(&out, vmdl.Action_Graph_Clip{slot, sequence, weapon.role_loops(role), variants[:], role == .Tactical_Reload})
	}
	return out[:]
}

// The graph's clips, and whether it has an idle to rest on: the setup's
// idle, else the rest clip clip_entries held (see there).
@(private = "file")
graph_clips_with_rest :: proc(animations: map[weapon.Animation_Role]weapon.Animation_Binding, sequences: []string, rest: string) -> (clips: []vmdl.Action_Graph_Clip, has_idle: bool) {
	clips = graph_clips(animations, sequences)
	for c in clips {
		if c.slot == .Idle {
			return clips, true
		}
	}
	if rest == "" {
		return clips, false
	}
	with_idle := make([dynamic]vmdl.Action_Graph_Clip, 0, len(clips) + 1, context.temp_allocator)
	append(&with_idle, vmdl.Action_Graph_Clip{.Idle, rest, true, nil, false})
	append(&with_idle, ..clips)
	return with_idle[:], true
}

// Bakes a session into Assets/weapons/<name>/ (WeaponBaker.BakeAsync): the
// textured weapon model with its clips, attachments and action graph, the
// first-person viewmodel when the file has arms, the prefabs and the setup.
weapon_bake :: proc(s: Services, session: ^Weapon_Session, request: Weapon_Bake_Request, allocator := context.allocator) -> (result: Weapon_Bake_Result, error: string) {
	context.allocator = allocator
	start := time.tick_now()
	result.notes = make([dynamic]string)
	result.timings = make([dynamic]Weapon_Timing)
	tick :: proc(r: ^Weapon_Bake_Result, stage: string, start: ^time.Tick) {
		now := time.tick_now()
		append(&r.timings, Weapon_Timing{stage, time.duration_milliseconds(time.tick_diff(start^, now))})
		start^ = now
	}
	project := s.files.absolute_path(request.project, context.temp_allocator)
	if strings.has_suffix(strings.to_lower(project, context.temp_allocator), ".sbproj") {
		project = filepath.dir(project)
	}
	assets := join({project, "Assets"})
	if s.files.kind(assets) != .Directory {
		return result, fmt.aprintf("%s has no Assets folder; give the project folder.", project)
	}
	setup := &session.setup
	a := session.analysis
	name := weapon.engine_sequence(setup.name)
	folder := weapon_bake_folder(s, assets, request.folder, name, a.asset.source_path)
	setup.output_folder = folder
	// The file it is made of now, also when it takes an older one's place.
	setup.source = a.asset.source_path
	b := Bake{s = s, session = session, assets = assets, folder = folder, name = name, result = &result}
	result.folder = folder
	// Materials. A VMDL source keeps its own (they are s&box's already).
	if len(session.vmdl_remaps) > 0 {
		for m, i in session.materials.materials {
			for r in session.vmdl_remaps {
				if strings.equal_fold(strings.trim_suffix(filepath.base(r.from), ".vmat"), strings.trim_suffix(m.name, ".vmat")) {
					b.vmats[i] = r.to
				}
			}
		}
	} else if materials, material_error := export_materials(s, &session.materials, join({assets, folder, "materials"}), assets); material_error != "" {
		append(&result.notes, fmt.aprintf("Materials: %s", material_error))
	} else {
		b.vmats = materials.vmats
		for m in materials.missing {
			append(&result.notes, fmt.aprintf("%s Matched by name instead.", m))
		}
		generated := make([dynamic]string, context.temp_allocator)
		for o in materials.outputs {
			for _, v in materials.vmats {
				if strings.equal_fold(relative_to_assets(assets, o.path), v) {
					append(&generated, strings.to_lower(string(o.data), context.temp_allocator))
					arm_put(&b.files, o.path, o.data)
					break
				}
			}
		}
		// A source's own .vmat files come copied with their textures, and name
		// paths that are not this project's: only what the generated ones use
		// is kept.
		for o in materials.outputs {
			file := strings.to_lower(relative_to_assets(assets, o.path), context.temp_allocator)
			used := false
			for text in generated {
				used ||= strings.contains(text, file)
			}
			if !used {
				continue
			}
			arm_put(&b.files, o.path, o.data)
		}
	}
	b.skins = weapon_skins_bake(&b)
	b.sounds = weapon_sounds_bake(&b)
	tick(&result, "materials", &start)
	// The world model: the weapon body as the fixed root, parts under it.
	keep, reloads := weapon_kept(setup)
	rig := weapon.export_rig_build(a, keep, reloads, context.temp_allocator)
	mesh_file := strings.concatenate({folder, "/generated/", name, ".dmx"})
	put_bytes(&b, mesh_file, mesh_dmx(&b, &rig.asset, rig.triangles, name))
	sequences := make([dynamic]string)
	anims, rest := clip_entries(&b, &rig.asset, "", &sequences, setup.weapon_animations, setup.events[:])
	result.sequences = sequences[:]
	tick(&result, "model data", &start)
	model_path := strings.concatenate({folder, "/", name, ".vmdl"})
	graph_path := ""
	clips, has_idle := graph_clips_with_rest(setup.weapon_animations, sequences[:], rest)
	if has_idle {
		graph_path = strings.concatenate({folder, "/", name, ".vanmgrph"})
		text, _, graph_error := vmdl.write_weapon_action_graph(name, clips, "", model_path, context.temp_allocator)
		if graph_error != "" {
			append(&result.notes, graph_error)
			graph_path = ""
		} else {
			put_text(&b, graph_path, text)
		}
	}
	root := weapon.index_of(rig.asset.skeleton, rig.root_name)
	root_world := rig.asset.skeleton.rest_world[root]
	attachments := make([dynamic]vmdl.Weapon_Model_Attachment, context.temp_allocator)
	place :: proc(list: ^[dynamic]vmdl.Weapon_Model_Attachment, a: ^weapon.Weapon_Analysis, rig: ^weapon.Export_Rig, root_world: weapon.XForm, name, bone: string, local: weapon.XForm) {
		if weapon.index_of(rig.asset.skeleton, bone) >= 0 {
			append(list, vmdl.Weapon_Model_Attachment{name, weapon.engine_bone(bone), local.pos, quat_of(local.rot)})
			return
		}
		si := weapon.index_of(a.asset.skeleton, bone)
		world := si >= 0 ? weapon.compose(a.asset.skeleton.rest_world[si], local) : local
		on_root := weapon.to_local(root_world, world)
		append(list, vmdl.Weapon_Model_Attachment{name, weapon.engine_bone(rig.root_name), on_root.pos, quat_of(on_root.rot)})
	}
	if m, ok := setup.muzzle.?; ok {
		place(&attachments, a, &rig, root_world, "muzzle", m.bone, {m.position * setup.scale, m.rotation})
	}
	if e, ok := setup.eject.?; ok {
		place(&attachments, a, &rig, root_world, "eject", e.bone, {e.position * setup.scale, e.rotation})
	}
	// Where each hand grips the weapon (the grip surface's frame), the same
	// for every character: the prefab, not the shared model, holds the wrists.
	if session.has_grip && setup.primary.enabled {
		r := weapon.to_local(root_world, weapon.surface_frame_xf({contact = setup.primary.contact, normal = setup.primary.normal, axis = setup.primary.axis}))
		append(&attachments, vmdl.Weapon_Model_Attachment{"hand_r", weapon.engine_bone(rig.root_name), r.pos, quat_of(r.rot)})
		if sup, has := setup.support.?; has && sup.enabled && setup.use_support_hand {
			lx := weapon.to_local(root_world, weapon.surface_frame_xf({contact = sup.contact, normal = sup.normal, axis = sup.axis}))
			append(&attachments, vmdl.Weapon_Model_Attachment{"hand_l", weapon.engine_bone(rig.root_name), lx.pos, quat_of(lx.rot)})
		}
	}
	attached := weapon_attachments_bake(&b)
	attached_sounds := weapon_attachment_sounds_bake(&b, attached)
	attached_lenses := weapon_lens_bake(&b, attached)
	attached_images := weapon_lens_images_bake(&b, attached, attached_lenses)
	weapon_attachment_points(session, &rig.asset.skeleton, rig.root_name, nil, "", &attachments)
	keep_bones := make([dynamic]string, context.temp_allocator)
	for p in setup.parts {
		if p.bone != "" && weapon.index_of(rig.asset.skeleton, p.bone) >= 0 {
			append(&keep_bones, weapon.engine_bone(p.bone))
		}
	}
	put_text(&b, model_path, weapon_collision_add(&b, &rig, vmdl.write_weapon_model({mesh_file = mesh_file, animations = anims, attachments = attachments[:], keep_bones = keep_bones[:], anim_graph = graph_path, skins = b.skins})))
	result.model = model_path
	result.graph = graph_path
	// The first-person viewmodel: the file's own arms, weapon and camera, or
	// the gun with the arms added to it.
	fp, has_fp := weapon.First_Person_Rig{}, false
	fp_animations, fp_events, fp_bones := setup.weapon_animations, setup.events[:], []string{}
	if arms := session.arms; arms != nil {
		fp, has_fp = arms.rig, true
		fp_animations, fp_events, fp_bones = arms.animations, arms.events[:], arms.bones
	} else if setup.export_first_person {
		fp, has_fp = weapon.first_person_build(a, keep, context.temp_allocator)
	}
	if has_fp {
		fp_name := strings.concatenate({name, "_fp"})
		fp_mesh := strings.concatenate({folder, "/generated/", fp_name, ".dmx"})
		put_bytes(&b, fp_mesh, mesh_dmx(&b, &fp.asset, fp.triangles, fp_name))
		fp_sequences := make([dynamic]string)
		fp_anims, fp_rest := clip_entries(&b, &fp.asset, "fp_", &fp_sequences, fp_animations, fp_events)
		result.fp_sequences = fp_sequences[:]
		fp_model := strings.concatenate({folder, "/", fp_name, ".vmdl"})
		fp_attachments := make([dynamic]vmdl.Weapon_Model_Attachment, context.temp_allocator)
		for point in ([2]struct {
				name: string,
				p:    Maybe(weapon.Point_Setup),
			}{{"muzzle", setup.muzzle}, {"eject", setup.eject}}) {
			p := point.p.? or_continue
			bone := p.bone
			if session.arms != nil {
				bone = session.arms.renamed[bone] or_else bone
			}
			if weapon.index_of(fp.asset.skeleton, bone) >= 0 {
				append(&fp_attachments, vmdl.Weapon_Model_Attachment{point.name, weapon.engine_bone(bone), p.position * setup.scale, quat_of(p.rotation)})
			}
		}
		if arms := session.arms; arms != nil {
			weapon_attachment_points(session, &fp.asset.skeleton, fp.asset.skeleton.bones[0].name, arms.renamed, arms.magazine, &fp_attachments)
		} else {
			weapon_attachment_points(session, &fp.asset.skeleton, fp.asset.skeleton.bones[0].name, nil, "", &fp_attachments)
		}
		fp_graph := ""
		fp_clips, fp_idle := graph_clips_with_rest(fp_animations, fp_sequences[:], fp_rest)
		if fp_idle {
			fp_graph = strings.concatenate({folder, "/", fp_name, ".vanmgrph"})
			camera := fp.camera_bone != "" ? weapon.engine_bone(fp.camera_bone) : ""
			text, _, e := vmdl.write_weapon_action_graph(fp_name, fp_clips, camera, fp_model, context.temp_allocator)
			if e == "" {
				put_text(&b, fp_graph, text)
			} else {
				fp_graph = ""
			}
		}
		put_text(&b, fp_model, vmdl.write_weapon_model({mesh_file = fp_mesh, animations = fp_anims, attachments = fp_attachments[:], keep_bones = fp_bones, anim_graph = fp_graph, skins = b.skins}))
		result.fp_model = fp_model
		result.fp_graph = fp_graph
		result.fp_prefab = strings.concatenate({folder, "/", fp_name, ".prefab"})
		fp_loop := fp_graph == "" && len(fp_sequences) > 0 ? fp_sequences[0] : ""
		eye, fov, eye_source := weapon_eye(session)
		// The added arms have a hit for every swing, after them all.
		swings := 0
		if fire, has := fp_animations[.Fire]; setup.type == .Melee && has {
			swings = session.arms != nil ? weapon.MELEE_SWINGS : 1 + len(fire.variants)
		}
		put_text(&b, result.fp_prefab, viewmodel_prefab(&b, result.fp_prefab, fp_name, fp_model, fp_loop, eye, session.arms != nil ? weapon.FIRST_PERSON_ARMS_MODEL : "", gun_timing(setup.type, &fp.asset, fp_animations, fp_events), swings, .Attack2 in fp_animations))
		append(&result.notes, fmt.aprintf("First-person viewmodel: %s, seen from %s, framed for a %.0f degree field of view. Parent %s under the camera.", fp_name, eye_source, fov, filepath.base(result.fp_prefab)))
	}
	tick(&result, "viewmodel", &start)
	third_person_notes := make([dynamic]string)
	third_person :: proc(s: Services, session: ^Weapon_Session, project, folder: string, request: Weapon_Bake_Request, result: ^Weapon_Bake_Result, notes: ^[dynamic]string, clear_head: bool) {
		clear(notes)
		clips, clip_notes, clips_error := weapon_third_person_retarget(s, session, project, folder, request.engine, request.dry_run, clear_head)
		if clips_error != "" {
			append(notes, fmt.aprintf("Third-person clips: %s", clips_error))
			return
		}
		result.clips_model = clips
		append(notes, ..clip_notes)
	}
	// The grip is solved again in every frame of the clips the character
	// plays, the weapon kept clear of the head and body (weapon_clip_frames):
	// clips of other rigs are retargeted first as they come, then again
	// once the grip is solved, their swings moved out of the head where
	// the hand alone can't keep the weapon clear.
	solve := session.has_grip && !request.dry_run
	own_clips := weapon_character_clips_used(session) > 0
	if own_clips {
		third_person(s, session, project, folder, request, &result, &third_person_notes, !solve)
	}
	if solve {
		if frames, frames_error := weapon_clip_frames(&b, request.engine, false); frames_error != "" {
			append(&result.notes, fmt.aprintf("Third-person clips' poses: %s", frames_error))
		} else if len(frames) > 0 {
			session.frames = frames
			weapon_solve(session)
		}
		if own_clips {
			third_person(s, session, project, folder, request, &result, &third_person_notes, true)
		}
	}
	append(&result.notes, ..third_person_notes[:])
	// The prefabs.
	result.prefab = strings.concatenate({folder, "/", name, ".prefab"})
	// Without a graph (a file with one clip that plays no role the graph
	// needs) the models loop their first clip instead of the bind pose.
	rest_sequence := graph_path == "" && len(sequences) > 0 ? sequences[0] : ""
	put_text(&b, result.prefab, weapon_prefab(&b, result.prefab, name, model_path, rest_sequence, gun_timing(setup.type, &rig.asset, setup.weapon_animations, setup.events[:])))
	if session.has_grip {
		body, body_error := weapon_character_body(&b, request.engine, request.dry_run)
		if body_error != "" {
			append(&result.notes, body_error)
		} else if body != "" {
			result.body = body
			result.body_graph = strings.concatenate({strings.trim_suffix(body, ".vmdl"), ".vanmgrph"})
			append(&result.notes, fmt.aprintf("Third person: %s, the %s with the weapon's layer over its own graph while it holds the weapon (holdtype %d): the weapon's third-person clips on b_attack, b_reload and b_deploy, and the hands kept on their IK targets.", filepath.base(body), weapon.CHARACTER_NAMES[session.character.kind], weapon.effective_hold_type(setup)))
		}
		result.character_prefab = strings.concatenate({folder, "/", name, "_", weapon.CHARACTER_NAMES[session.character.kind], ".prefab"})
		put_text(&b, result.character_prefab, character_prefab(session, result.character_prefab, name, model_path, rest_sequence, result.body))
	}
	// How far the weapon stays from the head and body in the clips as baked.
	if solve && len(session.frames) > 0 {
		if baked, baked_error := weapon_clip_frames(&b, request.engine, true); baked_error == "" && len(baked) > 0 {
			posed := weapon.pose_world_of(&session.grip.posed)
			in_hand := weapon.to_local(posed[weapon.hang_bone(&session.rig)], weapon.compose(posed[session.rig.hold_bone], session.grip.weapon_in_hold))
			session.frames = baked
			session.body_gap = weapon.frames_gap(session.body_points, in_hand, baked)
			gap := session.body_gap
			note := fmt.aprintf("Third person: the weapon stays clear of the head and body in all %d frames of its clips judged (a frame in three); it comes %.1f in from the %s at the closest.", len(baked), gap.gap, weapon.body_part_label(gap.part))
			if gap.over < 0 {
				note = fmt.aprintf("Third person: in %d frames of its clips judged (a frame in three), the weapon comes %.1f in from the %s at the closest, %.1f in inside the margin it keeps.", len(baked), gap.gap, weapon.body_part_label(gap.part), -gap.over)
			}
			append(&result.notes, note)
		}
	}
	if weapon.stats_apply(setup.type) {
		if setup.type == .Throwable {
			result.thrown = strings.concatenate({folder, "/", name, "_thrown.prefab"})
			put_text(&b, result.thrown, thrown_prefab(&b, result.thrown))
		}
		if weapon.is_firearm(setup.type) || setup.type == .Throwable {
			result.ammo = strings.concatenate({folder, "/", name, ".ammo"})
			put_text(&b, result.ammo, weapon_ammo(session))
		}
		result.weapon_prefab = strings.concatenate({folder, "/", name, "_weapon.prefab"})
		result.icon = strings.concatenate({folder, "/", name, "_icon.png"})
		result.entry = strings.concatenate({folder, "/", name, ".sent"})
		images := weapon_images(s, session, context.temp_allocator)
		own: model.Image
		if setup.thumbnail.image != "" {
			problem: string
			if own, problem = weapon_thumbnail_image(s, setup.thumbnail.image, context.temp_allocator); problem != "" {
				append(&result.notes, fmt.aprintf("Thumbnail: %s The weapon was drawn instead.", problem))
			}
		}
		put_bytes(&b, result.icon, texture.encode_png(weapon_thumbnail_draw(session, images, own, .Icon, context.temp_allocator)))
		// The picture the spawn menu shows for the entry as the project runs,
		// and the editor's own of it, which publishing sends along.
		menu := texture.encode_png(weapon_thumbnail_draw(session, images, own, .Menu, context.temp_allocator))
		put_bytes(&b, strings.concatenate({result.entry, "_c.t.png"}), menu)
		arm_put(&b.files, join({project, ".sbox", "thumbnails", strings.concatenate({result.entry, ".png"}, context.temp_allocator)}), menu)
		put_text(&b, result.entry, weapon_entry(session, &result))
		put_text(&b, result.weapon_prefab, weapon_item_prefab(&b, attached, attached_sounds, attached_lenses, attached_images))
		arm_put_text(&b.files, join({project, "Code", "ToolgunWeapon.cs"}), WEAPON_CODE + WEAPON_THROW_CODE)
		append(&result.notes, fmt.aprintf("The weapon with its stats: %s, to put in a player's inventory or a scene.", filepath.base(result.weapon_prefab)))
	}
	// The setup, so a rebake keeps every choice.
	result.setup = strings.concatenate({folder, "/", name, ".weapon.json"})
	put_text(&b, result.setup, weapon.setup_to_json(setup, context.temp_allocator))
	tick(&result, "prefabs", &start)
	files := make([dynamic]string)
	for o in b.files.outputs {
		append(&files, strings.clone(o.path))
	}
	result.files = files[:]
	if request.dry_run {
		return result, ""
	}
	for o in b.files.outputs {
		if !s.files.make_directory(filepath.dir(o.path)) || !s.files.write_file(o.path, o.data) {
			return result, fmt.aprintf("Could not write %s.", o.path)
		}
	}
	tick(&result, "write", &start)
	return result, ""
}

@(private)
relative_to_assets :: proc(assets, path: string) -> string {
	r, err := filepath.rel(assets, path, context.temp_allocator)
	if err != nil {
		return path
	}
	out, _ := strings.replace_all(r, "\\", "/", context.temp_allocator)
	return out
}

@(private)
quat_of :: proc(q: weapon.Quat) -> quaternion128 {
	return quaternion(w = q.w, x = q.x, y = q.y, z = q.z)
}

// ---- prefabs ------------------------------------------------------------------------------------------

@(private)
num :: proc(v: f32) -> string {
	if math.is_nan(v) || math.is_inf(v) {
		return "0"
	}
	return fmt.tprintf("%.6g", abs(v) < 1e-7 ? 0 : v)
}

@(private = "file")
vec_text :: proc(v: weapon.Vec3) -> string {
	return strings.concatenate({num(v.x), ",", num(v.y), ",", num(v.z)}, context.temp_allocator)
}

@(private = "file")
rot_text :: proc(q: weapon.Quat) -> string {
	return strings.concatenate({num(q.x), ",", num(q.y), ",", num(q.z), ",", num(q.w)}, context.temp_allocator)
}

@(private)
game_object :: proc(id, name: string, x: weapon.XForm, components, children: jsondoc.Array, tags := "") -> jsondoc.Object {
	o := make(jsondoc.Object)
	jsondoc.set(&o, "__guid", id)
	jsondoc.set(&o, "__version", jsondoc.Number("2"))
	jsondoc.set(&o, "Flags", jsondoc.Number("0"))
	jsondoc.set(&o, "Name", name)
	jsondoc.set(&o, "Position", vec_text(x.pos))
	jsondoc.set(&o, "Rotation", rot_text(x.rot))
	jsondoc.set(&o, "Scale", string("1,1,1"))
	jsondoc.set(&o, "Tags", tags)
	jsondoc.set(&o, "Enabled", true)
	jsondoc.set(&o, "NetworkMode", jsondoc.Number("2"))
	jsondoc.set(&o, "NetworkFlags", jsondoc.Number("0"))
	jsondoc.set(&o, "NetworkOrphaned", jsondoc.Number("0"))
	jsondoc.set(&o, "NetworkTransmit", true)
	jsondoc.set(&o, "OwnerTransfer", jsondoc.Number("1"))
	jsondoc.set(&o, "Components", components)
	jsondoc.set(&o, "Children", children)
	return o
}

@(private)
Renderer_Options :: struct {
	graph:        bool,
	bone_objects: bool,
	overlay:      bool,
	parameters:   jsondoc.Object,
	shadows_only: bool,
	// The clip to loop when the renderer plays no graph.
	sequence:     string,
}

@(private)
renderer :: proc(id, model_path: string, options: Renderer_Options) -> jsondoc.Object {
	c := make(jsondoc.Object)
	jsondoc.set(&c, "__type", string("Sandbox.SkinnedModelRenderer"))
	jsondoc.set(&c, "__guid", id)
	jsondoc.set(&c, "__enabled", true)
	jsondoc.set(&c, "Flags", jsondoc.Number("0"))
	jsondoc.set(&c, "BodyGroups", jsondoc.Number("18446744073709551615"))
	jsondoc.set(&c, "BoneMergeTarget", nil)
	jsondoc.set(&c, "CreateAttachments", options.bone_objects)
	jsondoc.set(&c, "CreateBoneObjects", options.bone_objects)
	jsondoc.set(&c, "LodOverride", nil)
	jsondoc.set(&c, "MaterialGroup", nil)
	jsondoc.set(&c, "MaterialOverride", nil)
	jsondoc.set(&c, "Materials", nil)
	jsondoc.set(&c, "Model", model_path)
	jsondoc.set(&c, "Morphs", make(jsondoc.Object))
	jsondoc.set(&c, "Parameters", options.parameters != nil ? options.parameters : make(jsondoc.Object))
	jsondoc.set(&c, "PlaybackRate", jsondoc.Number("1"))
	render := make(jsondoc.Object)
	jsondoc.set(&render, "GameLayer", !options.overlay)
	jsondoc.set(&render, "OverlayLayer", options.overlay)
	jsondoc.set(&render, "BloomLayer", false)
	jsondoc.set(&render, "AfterUILayer", false)
	jsondoc.set(&c, "RenderOptions", render)
	jsondoc.set(&c, "RenderType", string(options.overlay ? "Off" : "On"))
	sequence := make(jsondoc.Object)
	jsondoc.set(&sequence, "Name", options.sequence != "" ? jsondoc.Value(options.sequence) : nil)
	jsondoc.set(&sequence, "Looping", true)
	jsondoc.set(&sequence, "Blending", false)
	jsondoc.set(&c, "Sequence", sequence)
	jsondoc.set(&c, "Tint", string("1,1,1,1"))
	jsondoc.set(&c, "UseAnimGraph", options.graph)
	return c
}

@(private)
prefab_document :: proc(root: jsondoc.Object, menu := "") -> string {
	r := root
	jsondoc.set(&r, "__variables", make(jsondoc.Array))
	doc := make(jsondoc.Object)
	jsondoc.set(&doc, "RootObject", r)
	jsondoc.set(&doc, "ResourceVersion", jsondoc.Number("2"))
	// Where the editor's menu of objects to create lists it.
	jsondoc.set(&doc, "ShowInMenu", menu != "")
	jsondoc.set(&doc, "MenuPath", menu != "" ? jsondoc.Value(strings.clone(menu)) : nil)
	jsondoc.set(&doc, "MenuIcon", nil)
	jsondoc.set(&doc, "DontBreakAsTemplate", false)
	jsondoc.set(&doc, "__references", make(jsondoc.Array))
	jsondoc.set(&doc, "__version", jsondoc.Number("2"))
	return jsondoc.to_string(doc)
}

@(private)
guid :: proc(prefab, part: string) -> string {
	return arm_guid(strings.concatenate({prefab, "/", part}, context.temp_allocator), context.temp_allocator)
}

@(private = "file")
reference :: proc(kind, id: string) -> jsondoc.Object {
	o := make(jsondoc.Object)
	jsondoc.set(&o, "_type", string("gameobject"))
	jsondoc.set(&o, "go", id)
	return o
}

// The weapon in the hold bone as a game's own animation leaves that bone,
// with no IK turning the firing hand to the grip as the solve and the
// character's prefab do: aimed as the solve aims it, its grip in the palm.
// Put there by the solve's turned hand instead, a rifle pointed up by 45
// degrees in a player's hands.
@(private = "file")
weapon_in_animated_hold :: proc(session: ^Weapon_Session) -> weapon.XForm {
	if !session.has_grip {
		return weapon.XFORM_IDENTITY
	}
	if weapon.throw_in_fingers(&session.setup) {
		return weapon.compose(weapon.throw_seat(session.grip.right_request.surface), session.setup.ik.weapon_offset)
	}
	c := &session.rig
	world := weapon.pose_world_of(&session.reference)
	aim := weapon.compose(world[c.hold_bone], session.solved_in_hold).rot
	seated := weapon.XForm{world[c.right.hand].pos - weapon.rotate(aim, session.grip.right.wrist.pos), aim}
	return weapon.to_local(world[c.hold_bone], weapon.compose(seated, session.setup.ik.weapon_offset))
}

// The weapon as the character holds it: a holder to put under the
// character's hold bone object, the weapon at the solved offset in it, and
// the hand targets on the weapon for CitizenAnimationHelper's IK.
@(private = "file")
weapon_holder :: proc(session: ^Weapon_Session, prefab, name, model_path, sequence: string, in_hold: weapon.XForm, components: jsondoc.Array) -> jsondoc.Object {
	weapon_children := make(jsondoc.Array)
	if session.has_grip {
		append(&weapon_children, game_object(guid(prefab, "ik right"), "ik_hand_R", session.grip.right.wrist, make(jsondoc.Array), make(jsondoc.Array)))
		if l, ok := session.grip.left.?; ok {
			append(&weapon_children, game_object(guid(prefab, "ik left"), "ik_hand_L", l.wrist, make(jsondoc.Array), make(jsondoc.Array)))
		}
	}
	if muzzle, ok := session.setup.muzzle.?; ok && weapon.is_firearm(session.setup.type) {
		append(&weapon_children, game_object(guid(prefab, "muzzle"), "muzzle", {muzzle.canonical, weapon.QUAT_IDENTITY}, make(jsondoc.Array), make(jsondoc.Array)))
	}
	if eject, ok := session.setup.eject.?; ok && weapon.is_firearm(session.setup.type) {
		append(&weapon_children, game_object(guid(prefab, "eject"), "eject", {eject.canonical, weapon.EJECT_ROTATION}, make(jsondoc.Array), make(jsondoc.Array)))
	}
	model_components := make(jsondoc.Array)
	visible := session.analysis == nil || !session.analysis.hands_only
	r := renderer(guid(prefab, "weapon renderer"), model_path, {graph = sequence == "", bone_objects = true, sequence = sequence})
	if !visible {
		jsondoc.set(&r, "__enabled", false)
	}
	append(&model_components, r)
	model_object := game_object(guid(prefab, "weapon"), "model", in_hold, model_components, weapon_children)
	children := make(jsondoc.Array)
	append(&children, model_object)
	return game_object(guid(prefab, "holder"), name, weapon.XFORM_IDENTITY, components, children, "weapon")
}

@(private = "file")
weapon_prefab :: proc(b: ^Bake, prefab, name, model_path, sequence: string, timing: Gun_Timing) -> string {
	session := b.session
	// What a game holding it plays on it: its clips, and the flash and tracer
	// others see.
	components := make(jsondoc.Array)
	append(&components, weapon_model_component(b, prefab, guid(prefab, "weapon"), guid(prefab, "weapon renderer"), timing))
	return prefab_document(weapon_holder(session, prefab, name, model_path, sequence, weapon_in_animated_hold(session), components))
}

// The character holding the weapon: its renderer with bone objects down to
// the hold bone's parent (the firing hand), the weapon there where the hold
// bone held it in the solve, the holdtype set and the support hand on the
// weapon through CitizenAnimationHelper. With the weapon moved in the hand by
// the user, the firing hand reaches it through the helper too, to a target on
// the chest where the preview's hand holds it. The weapon hangs from a plain
// object, not from the animated hold bone: other rigs' clips and the
// Citizen's launcher reload move hold_R off the hand (7.5 in), and its bind
// pose is not where the animations hold it (4.5 in off the Citizen's fist).
@(private = "file")
character_prefab :: proc(session: ^Weapon_Session, prefab, name, model_path, sequence, body_model: string) -> string {
	c := session.character
	hold := session.rig.hold_bone
	chain := make([dynamic]int, context.temp_allocator)
	for x := hold; x >= 0; x = c.skeleton.bones[x].parent {
		inject_at(&chain, 0, x)
	}
	hold_local := weapon_hold_local(session)
	follow := weapon_offset_moved(session.held_offset)
	anchor := follow ? weapon_right_anchor(session) : -1
	holder := weapon_holder(session, prefab, name, model_path, sequence, session.has_grip ? session.grip.weapon_in_hold : weapon.XFORM_IDENTITY, make(jsondoc.Array))
	node := holder
	for k := len(chain) - 1; k >= 0; k -= 1 {
		bone := chain[k]
		children := make(jsondoc.Array)
		append(&children, node)
		if bone == anchor {
			posed := weapon.pose_world_of(&session.grip.posed)
			wrist := weapon.compose(weapon.compose(posed[hold], session.grip.weapon_in_hold), session.grip.right.wrist)
			append(&children, game_object(guid(prefab, "ik right target"), "ik_target_hand_R", weapon.to_local(posed[anchor], wrist), make(jsondoc.Array), make(jsondoc.Array)))
		}
		if bone == hold {
			node = game_object(guid(prefab, "weapon hold"), "weapon_hold", hold_local, make(jsondoc.Array), children)
			continue
		}
		node = game_object(guid(prefab, c.skeleton.bones[bone].name), c.skeleton.bones[bone].name, c.skeleton.bones[bone].rest, make(jsondoc.Array), children)
	}
	params := make(jsondoc.Object)
	ints := make(jsondoc.Object)
	jsondoc.set(&ints, "holdtype", jsondoc.Number(fmt.tprintf("%d", weapon.effective_hold_type(&session.setup))))
	jsondoc.set(&params, "ints", ints)
	body_id := guid(prefab, "character renderer")
	body_go := guid(prefab, "character")
	components := make(jsondoc.Array)
	append(&components, renderer(body_id, body_model != "" ? body_model : c.model, {graph = true, bone_objects = true, parameters = params}))
	helper := make(jsondoc.Object)
	jsondoc.set(&helper, "__type", string("Sandbox.CitizenAnimationHelper"))
	jsondoc.set(&helper, "__guid", guid(prefab, "helper"))
	jsondoc.set(&helper, "__enabled", true)
	jsondoc.set(&helper, "Flags", jsondoc.Number("0"))
	jsondoc.set(&helper, "BodyWeight", jsondoc.Number("1"))
	jsondoc.set(&helper, "EyeSource", nil)
	jsondoc.set(&helper, "EyesWeight", jsondoc.Number("1"))
	jsondoc.set(&helper, "HeadWeight", jsondoc.Number("1"))
	jsondoc.set(&helper, "Height", nil)
	jsondoc.set(&helper, "IkLeftFoot", nil)
	if _, ok := session.grip.left.?; ok && session.setup.use_support_hand {
		jsondoc.set(&helper, "IkLeftHand", reference("gameobject", guid(prefab, "ik left")))
	} else {
		jsondoc.set(&helper, "IkLeftHand", nil)
	}
	jsondoc.set(&helper, "IkRightFoot", nil)
	if anchor >= 0 {
		jsondoc.set(&helper, "IkRightHand", reference("gameobject", guid(prefab, "ik right target")))
	} else {
		jsondoc.set(&helper, "IkRightHand", nil)
	}
	jsondoc.set(&helper, "LookAt", nil)
	jsondoc.set(&helper, "LookAtEnabled", false)
	target := make(jsondoc.Object)
	jsondoc.set(&target, "_type", string("component"))
	jsondoc.set(&target, "component_id", body_id)
	jsondoc.set(&target, "go", body_go)
	jsondoc.set(&target, "component_type", string("SkinnedModelRenderer"))
	jsondoc.set(&helper, "Target", target)
	append(&components, helper)
	children := make(jsondoc.Array)
	append(&children, node)
	root := game_object(body_go, strings.concatenate({name, " (", weapon.CHARACTER_NAMES[c.kind], ")"}, context.temp_allocator), weapon.XFORM_IDENTITY, components, children)
	return prefab_document(root)
}

// The hold bone in its parent (the firing hand) as the grip was solved, in
// the character's hold pose: where the prefab hangs the weapon and the body
// model puts the support hand's target.
@(private)
weapon_hold_local :: proc(session: ^Weapon_Session) -> weapon.XForm {
	hold := session.rig.hold_bone
	if session.has_grip && hold < len(session.grip.posed.locals) {
		return session.grip.posed.locals[hold]
	}
	return session.character.skeleton.bones[hold].rest
}

// The viewmodel: the model placed so the player's eye is the prefab's
// origin looking down +X; parent it under the first-person camera. hands is
// an arms model that follows the viewmodel's bones, "" for none.
@(private = "file")
viewmodel_prefab :: proc(b: ^Bake, prefab, name, model_path, sequence: string, eye: weapon.XForm, hands: string, timing: Gun_Timing, swings: int, heavy: bool) -> string {
	setup := &b.session.setup
	components := make(jsondoc.Array)
	view_go, view_component := guid(prefab, "viewmodel"), guid(prefab, "viewmodel renderer")
	append(&components, renderer(view_component, model_path, {graph = sequence == "", overlay = true, sequence = sequence}))
	view_children := make(jsondoc.Array)
	if hands != "" {
		r := renderer(guid(prefab, "hands renderer"), hands, {overlay = true})
		jsondoc.set(&r, "BoneMergeTarget", component_reference(view_component, view_go))
		// The arms alone, as the stock viewmodels show them.
		jsondoc.set(&r, "BodyGroups", jsondoc.Number("21"))
		hands_components := make(jsondoc.Array)
		append(&hands_components, r)
		append(&view_children, game_object(guid(prefab, "hands"), "Hands", weapon.XFORM_IDENTITY, hands_components, make(jsondoc.Array), "viewmodel"))
	}
	if muzzle, ok := setup.muzzle.?; ok && weapon.is_firearm(setup.type) {
		append(&view_children, game_object(guid(prefab, "muzzle"), "muzzle", {muzzle.canonical, weapon.QUAT_IDENTITY}, make(jsondoc.Array), make(jsondoc.Array)))
	}
	if eject, ok := setup.eject.?; ok && weapon.is_firearm(setup.type) {
		append(&view_children, game_object(guid(prefab, "eject"), "eject", {eject.canonical, weapon.EJECT_ROTATION}, make(jsondoc.Array), make(jsondoc.Array)))
	}
	view := game_object(view_go, "viewmodel", weapon.inverse(eye), components, view_children, "viewmodel")
	children := make(jsondoc.Array)
	append(&children, view)
	// Plays the graph's attack and reload, and the muzzle flash, when a
	// weapon that has this as its view model does.
	root_components := make(jsondoc.Array)
	model := weapon_model_component(b, prefab, view_go, view_component, timing)
	if swings > 0 {
		jsondoc.set(&model, "__type", string("ToolgunMeleeModel"))
		jsondoc.set(&model, "Swings", jsondoc.Number(fmt.tprintf("%d", swings)))
		jsondoc.set(&model, "HasHits", hands != "")
		jsondoc.set(&model, "HasHeavy", heavy)
	}
	append(&root_components, model)
	return prefab_document(game_object(guid(prefab, "root"), name, weapon.XFORM_IDENTITY, root_components, children))
}

@(private = "file")
component_reference :: proc(component, go: string) -> jsondoc.Object {
	o := make(jsondoc.Object)
	jsondoc.set(&o, "_type", string("component"))
	jsondoc.set(&o, "component_id", component)
	jsondoc.set(&o, "go", go)
	jsondoc.set(&o, "component_type", string("SkinnedModelRenderer"))
	return o
}

@(private)
prefab_reference :: proc(path: string) -> jsondoc.Value {
	if path == "" {
		return nil
	}
	o := make(jsondoc.Object)
	jsondoc.set(&o, "_type", string("gameobject"))
	jsondoc.set(&o, "prefab", path)
	return o
}

@(private)
component :: proc(id, type: string) -> jsondoc.Object {
	c := make(jsondoc.Object)
	jsondoc.set(&c, "__type", type)
	jsondoc.set(&c, "__guid", id)
	jsondoc.set(&c, "__enabled", true)
	jsondoc.set(&c, "Flags", jsondoc.Number("0"))
	return c
}

// What a gun's model is timed by: from a shot to its casing, and its reload
// clip's length, 0 where rounds are loaded one by one in a loop.
@(private = "file")
Gun_Timing :: struct {
	shell, reload: f32,
}

@(private = "file")
gun_timing :: proc(type: weapon.Weapon_Type, asset: ^weapon.Weapon_Asset, animations: map[weapon.Animation_Role]weapon.Animation_Binding, events: []weapon.Weapon_Event) -> (out: Gun_Timing) {
	seconds :: proc(asset: ^weapon.Weapon_Asset, animations: map[weapon.Animation_Role]weapon.Animation_Binding, roles: ..weapon.Animation_Role) -> f32 {
		for role in roles {
			if clip := weapon.find_clip(asset, animations[role].clip); clip != nil {
				return weapon.duration(clip^)
			}
		}
		return 0
	}
	out.shell = weapon.shell_delay(type, events, seconds(asset, animations, .Fire))
	if .Reload_Insert not_in animations {
		out.reload = seconds(asset, animations, .Reload, .Tactical_Reload, .Empty_Reload)
	}
	return
}

@(private = "file")
weapon_model_component :: proc(b: ^Bake, prefab, go, renderer_id: string, timing: Gun_Timing) -> jsondoc.Object {
	setup := &b.session.setup
	gun := weapon.is_firearm(setup.type)
	muzzle := gun && setup.muzzle != nil
	c := component(guid(prefab, "weapon model"), gun ? "ToolgunGunModel" : "Sandbox.BaseWeaponModel")
	jsondoc.set(&c, "Renderer", component_reference(renderer_id, go))
	jsondoc.set(&c, "MuzzleGameObject", muzzle ? jsondoc.Value(reference("gameobject", guid(prefab, "muzzle"))) : nil)
	jsondoc.set(&c, "ShellEjectGameObject", gun && setup.eject != nil ? jsondoc.Value(reference("gameobject", guid(prefab, "eject"))) : nil)
	if !gun {
		// Left unsaid they are a gun's: a blade fires no flash and no tracer.
		for effect in ([]string{"MuzzleEffect", "EjectBrass", "TracerEffect"}) {
			jsondoc.set(&c, effect, nil)
		}
		return c
	}
	jsondoc.set(&c, "ShellDelay", jsondoc.Number(num(timing.shell)))
	jsondoc.set(&c, "ReloadLength", jsondoc.Number(num(timing.reload)))
	// Left unsaid they are s&box's own.
	for key, kind in ([weapon.Effect_Kind]string{.Flash = "MuzzleEffect", .Shell = "EjectBrass", .Blast = ""}) {
		if key == "" {
			continue
		}
		if setup.effects[kind].use == .Off {
			jsondoc.set(&c, key, nil)
		} else if own := effect_prefab(b, kind); own != "" {
			jsondoc.set(&c, key, prefab_reference(own))
		}
	}
	return c
}

@(private = "file")
weapon_ammo :: proc(session: ^Weapon_Session) -> string {
	stats := weapon.setup_stats(&session.setup)
	o := make(jsondoc.Object)
	jsondoc.set(&o, "Title", session.setup.type == .Throwable ? session.setup.name : fmt.tprintf("%s ammo", session.setup.name))
	jsondoc.set(&o, "Icon", nil)
	// Room for the engine's own 120 rounds, or twice what it comes with.
	jsondoc.set(&o, "MaxReserve", jsondoc.Number(fmt.tprintf("%d", max(session.setup.type == .Throwable ? 10 : 120, int(stats[.Reserve]) * 2))))
	jsondoc.set(&o, "__references", make(jsondoc.Array))
	jsondoc.set(&o, "__version", jsondoc.Number("0"))
	return jsondoc.to_string(o)
}

// The weapon's entry in the spawn menu of Facepunch's sandbox and games made
// from it (its ScriptedEntity), which is where a weapon's category is kept.
@(private = "file")
weapon_entry :: proc(session: ^Weapon_Session, result: ^Weapon_Bake_Result) -> string {
	o := make(jsondoc.Object)
	jsondoc.set(&o, "Prefab", result.weapon_prefab)
	jsondoc.set(&o, "Title", session.setup.name)
	jsondoc.set(&o, "Description", nil)
	jsondoc.set(&o, "Category", weapon.setup_category(&session.setup))
	jsondoc.set(&o, "Developer", false)
	jsondoc.set(&o, "__references", make(jsondoc.Array))
	jsondoc.set(&o, "__version", jsondoc.Number("0"))
	return jsondoc.to_string(o)
}

// An image file as a texture property of a prefab, as the editor writes it.
@(private = "file")
image_texture :: proc(path: string) -> jsondoc.Object {
	data := make(jsondoc.Object)
	jsondoc.set(&data, "FilePath", path)
	jsondoc.set(&data, "MaxSize", jsondoc.Number("4096"))
	jsondoc.set(&data, "Lossless", true)
	o := make(jsondoc.Object)
	jsondoc.set(&o, "$compiler", string("texture"))
	jsondoc.set(&o, "$source", string("imagefile"))
	jsondoc.set(&o, "data", data)
	jsondoc.set(&o, "compiled", nil)
	return o
}

// What the engine's weapon leaves to a game. Its model shows while it is
// held as well, lying at its holder's feet, though its body and collider are
// off; its holder's left hand hangs where the stock pose has it; and a swing
// sounds like a bullet where it lands.
@(private = "file")
WEAPON_CODE :: `using System;
using System.Collections.Generic;
using System.Linq;
using Sandbox;
using Sandbox.Rendering;

/// <summary>
/// What the list of a weapon's attachments and skins does in the game.
/// </summary>
public enum ToolgunListMode
{
	/// <summary>There is no list: the reload key only reloads.</summary>
	Off,
	/// <summary>Holding the key opens it, and it is drawn.</summary>
	On,
	/// <summary>The same with nothing drawn, for a UI of your own that shows <see cref="ToolgunWeapon.ListRows"/>.</summary>
	OwnUI
}

/// <summary>
/// The list that changes a weapon's attachments and skins in the game, for
/// every weapon toolgun bakes. It is off until your code turns it on. Set
/// these from a file of your own: a bake writes this one again.
/// </summary>
public static class ToolgunList
{
	public static ToolgunListMode Mode { get; set; } = ToolgunListMode.Off;

	/// <summary>
	/// The input action that opens it when it is held, and for how many
	/// seconds. A shorter press of the reload key still reloads.
	/// </summary>
	public static string Action { get; set; } = "reload";
	public static float HoldTime { get; set; } = 0.3f;

	/// <summary>
	/// The middle of its left side on the screen, from 0 to 1, and its size.
	/// </summary>
	public static Vector2 Position { get; set; } = new( 0.56f, 0.5f );
	public static float Scale { get; set; } = 1f;

	public static string Font { get; set; } = "Roboto";
	public static Color Background { get; set; } = Color.Black.WithAlpha( 0.72f );
	public static Color Highlight { get; set; } = Color.White.WithAlpha( 0.16f );
	public static Color Text { get; set; } = Color.White;

	/// <summary>
	/// The line under the rows. Empty for none.
	/// </summary>
	public static string Hint { get; set; } = "Left click changes it, right click goes to the next";

	/// <summary>
	/// Draws the open list in place of the built-in one. Null for that one.
	/// </summary>
	public static Action<ToolgunWeapon, Painter> Draw { get; set; }
}

/// <summary>
/// A row of the list: a place on the weapon or its skin, and what it has now.
/// </summary>
/// <param name="Name">Such as Sight or Skin.</param>
/// <param name="Value">What is fitted there, or null for nothing.</param>
/// <param name="Next">Changes it to the next one.</param>
public sealed record ToolgunListRow( string Name, string Value, Action Next );

/// <summary>
/// A part of a reload that is heard on its own.
/// </summary>
public sealed class ToolgunReloadSound
{
	[Property] public SoundEvent Sound { get; set; }

	/// <summary>
	/// When in the reload it is heard, from 0 to 1.
	/// </summary>
	[Property, Range( 0, 1 )] public float Time { get; set; }
}

/// <summary>
/// s&box's own weapon with the sounds of its reload and draw, other looks to
/// change between, and a drop from before its holder's eyes. Written by
/// toolgun for the weapons it bakes.
/// </summary>
public class ToolgunWeapon : BaseCombatWeapon
{
	/// <summary>
	/// Heard as the weapon is drawn.
	/// </summary>
	[Property, Group( "Sounds" )] public SoundEvent DrawSound { get; set; }

	/// <summary>
	/// Heard for each round of a weapon loaded one at a time.
	/// </summary>
	[Property, Group( "Sounds" )] public SoundEvent RoundSound { get; set; }

	/// <summary>
	/// The reload's sounds, the first one first.
	/// </summary>
	[Property, Group( "Sounds" )] public List<ToolgunReloadSound> ReloadSounds { get; set; } = new();

	/// <summary>
	/// The looks the weapon has: the material groups of its models, its own
	/// look first.
	/// </summary>
	[Property, Group( "Skins" )] public List<string> Skins { get; set; } = new();

	/// <summary>
	/// The look it has now, one of <see cref="Skins"/>. Empty for its own.
	/// </summary>
	[Property, Sync, Group( "Skins" )] public string Skin { get; set; } = "";

	readonly List<SoundHandle> _reloadHeard = new();
	TimeSince _reloadFrom;
	float _reloadLasts;
	int _reloadNext;

	TimeSince _listKeyFrom = 10;
	bool _listKey, _listTap, _listAttack, _listNext;

	/// <summary>
	/// The list is open, for whoever holds the weapon.
	/// </summary>
	public bool IsListOpen { get; private set; }

	/// <summary>
	/// The row of <see cref="ListRows"/> a click changes.
	/// </summary>
	public int ListIndex { get; private set; }

	/// <summary>
	/// What can be changed on the weapon, whether or not the list is on.
	/// </summary>
	public virtual List<ToolgunListRow> ListRows()
	{
		var rows = new List<ToolgunListRow>();
		if ( Skins.Count > 1 )
			rows.Add( new( "Skin", SkinName, NextSkin ) );

		return rows;
	}

	protected virtual bool HasList => Skins.Count > 1;

	bool ListOn => ToolgunList.Mode != ToolgunListMode.Off && HasList;

	/// <summary>
	/// The reload key was pressed, or tapped where holding it opens the list.
	/// </summary>
	protected bool ReloadTapped => ListOn && string.Equals( ToolgunList.Action, "reload", StringComparison.OrdinalIgnoreCase ) ? _listTap : Input.Pressed( "reload" );

	/// <summary>
	/// Plays a sound of the weapon's, not from one side for who holds it.
	/// </summary>
	protected SoundHandle Hear( SoundEvent sound )
	{
		if ( Application.IsDedicatedServer || sound is null )
			return null;

		var heard = GameObject.PlaySound( sound );
		if ( heard.IsValid() && Network.IsOwner )
			heard.SpacialBlend = 0;

		return heard;
	}

	protected override void OnEquipped()
	{
		base.OnEquipped();
		ShowSkin();
		Hear( DrawSound );
	}

	protected override void OnReloadStarted()
	{
		_reloadFrom = 0;
		_reloadNext = 0;
		_reloadHeard.Clear();
		var rounds = IncrementalReloading ? int.Max( 1, int.Min( PrimaryClipSize - Clip1, Ammo1 ) ) : 1;
		_reloadLasts = ReloadTime * rounds;
		(WeaponModel as ToolgunGunModel)?.Pace( _reloadLasts );
		base.OnReloadStarted();
	}

	protected override void OnReloadInserted()
	{
		base.OnReloadInserted();
		Hear( RoundSound );
	}

	protected override void OnReloadCancelled()
	{
		_reloadNext = ReloadSounds.Count;
		foreach ( var heard in _reloadHeard )
			heard?.Stop( 0.1f );

		_reloadHeard.Clear();
		base.OnReloadCancelled();
	}

	protected override void OnUpdate()
	{
		base.OnUpdate();
		while ( IsReloading && _reloadNext < ReloadSounds.Count && _reloadFrom >= ReloadSounds[_reloadNext].Time * _reloadLasts )
			_reloadHeard.Add( Hear( ReloadSounds[_reloadNext++].Sound ) );

		ShowSkin();
	}

	// ---- skins ----

	/// <summary>
	/// Gives the weapon one of its looks by name.
	/// </summary>
	public void SetSkin( string name )
	{
		if ( Skins.Contains( name ) )
			Skin = name;
	}

	public void NextSkin()
	{
		if ( Skins.Count > 1 )
			Skin = Skins[(int.Max( Skins.IndexOf( Skin ?? "" ), 0 ) + 1) % Skins.Count];
	}

	// Its own look is the first group of the models, which goes by its name:
	// set to no name, a renderer keeps showing the last one.
	void ShowSkin()
	{
		if ( Skins.Count < 2 || Application.IsDedicatedServer )
			return;

		var group = Skins.IndexOf( Skin ?? "" ) > 0 ? Skin : null;
		Wear( ViewModel, group );
		Wear( WorldModel, group );
		Wear( GetComponent<ToolgunHeldWeapon>()?.Model, group );
	}

	static void Wear( GameObject model, string group )
	{
		if ( model.IsValid() && model.GetComponentInChildren<BaseWeaponModel>( true )?.Renderer is { } body && body.IsValid() && body.Model is { MaterialGroupCount: > 1 } shown )
			body.MaterialGroup = group ?? shown.GetMaterialGroupName( 0 );
	}

	// ---- the list ----

	protected override void Think()
	{
		base.Think();
		if ( !ListOn )
		{
			IsListOpen = _listKey = _listTap = false;
			return;
		}

		var down = Input.Down( ToolgunList.Action );
		_listTap = !down && _listKey && _listKeyFrom <= ToolgunList.HoldTime + Time.Delta;
		if ( down && !_listKey )
			_listKeyFrom = 0;
		_listKey = down;

		var was = IsListOpen;
		IsListOpen = down && _listKeyFrom > ToolgunList.HoldTime;
		var attack = Input.Down( "attack1" );
		var next = Input.Down( "attack2" );
		if ( IsListOpen )
		{
			var rows = ListRows();
			if ( next && !_listNext )
				ListIndex++;
			ListIndex = ListIndex < rows.Count ? ListIndex : 0;
			if ( attack && !_listAttack )
				rows[ListIndex].Next();
		}
		else if ( was )
		{
			SetNextFire( 0.25f );
		}

		_listAttack = attack;
		_listNext = next;
	}

	protected override bool WantsReload() => ReloadTapped;

	protected override bool WantsPrimaryAttack() => !IsListOpen && base.WantsPrimaryAttack();

	protected override void OnHolstered()
	{
		IsListOpen = _listKey = false;
		base.OnHolstered();
	}

	public override void DrawHud( Painter painter, Vector2 crosshair )
	{
		base.DrawHud( painter, crosshair );
		DrawList( painter );
	}

	/// <summary>
	/// Draws the list while it is open and drawn at all.
	/// </summary>
	protected void DrawList( Painter painter )
	{
		if ( !IsListOpen || ToolgunList.Mode != ToolgunListMode.On )
			return;

		if ( ToolgunList.Draw is { } own )
		{
			own( this, painter );
			return;
		}

		using var scope = painter.Scope();
		var rows = ListRows();
		var size = Screen.Height / 1080f * ToolgunList.Scale;
		var hint = !string.IsNullOrEmpty( ToolgunList.Hint );
		var tall = (rows.Count * 34 + (hint ? 62 : 24)) * size;
		var box = new Rect( Screen.Width * ToolgunList.Position.x, Screen.Height * ToolgunList.Position.y - tall * 0.5f, 380 * size, tall );
		var text = ToolgunList.Text;
		painter.Stroke = Stroke.None;
		painter.Fill = ToolgunList.Background;
		painter.Rect( box, 8 * size );
		var y = box.Top + 12 * size;
		for ( var i = 0; i < rows.Count; i++ )
		{
			var row = new Rect( box.Left + 10 * size, y, box.Width - 20 * size, 30 * size );
			if ( i == ListIndex )
			{
				painter.Fill = ToolgunList.Highlight;
				painter.Rect( row, 5 * size );
			}

			Write( painter, rows[i].Name, new Rect( row.Left + 10 * size, y, 140 * size, row.Height ), 15 * size, Faded( text, 0.65f ), 400 );
			Write( painter, rows[i].Value ?? "None", new Rect( row.Left + 145 * size, y, row.Width - 150 * size, row.Height ), 15 * size, rows[i].Value is null ? Faded( text, 0.45f ) : text, 600 );
			y += 34 * size;
		}

		if ( hint )
			Write( painter, ToolgunList.Hint, new Rect( box.Left + 20 * size, y + 6 * size, box.Width - 40 * size, 24 * size ), 13 * size, Faded( text, 0.55f ), 400 );
	}

	string SkinName => Skins[int.Max( Skins.IndexOf( Skin ?? "" ), 0 )];

	static Color Faded( Color color, float share ) => color.WithAlpha( color.a * share );

	static void Write( Painter painter, string text, Rect rect, float size, Color color, int weight )
	{
		painter.TextStyle = new TextStyle( ToolgunList.Font, size, color ) { FontWeight = weight, Alignment = TextFlag.LeftCenter };
		painter.Text( text, rect );
	}

	// ---- dropping ----

	// A held weapon is kept at its holder's feet: it would start half in the
	// floor, against their legs.
	protected override bool OnDrop()
	{
		if ( Holder is not { } holder )
			return base.OnDrop();

		var aim = AimRay;
		var start = Scene.Trace.Ray( aim, 48f ).Radius( 6f ).IgnoreGameObjectHierarchy( holder.GameObject ).IgnoreGameObjectHierarchy( GameObject ).Run();
		WorldPosition = start.EndPosition;
		WorldRotation = Rotation.LookAt( aim.Forward );
		if ( !start.Hit )
			return base.OnDrop();

		// A long weapon would stick in what is in the way: it falls along it.
		WorldRotation = Rotation.FromYaw( WorldRotation.Yaw() + 90f );
		var dropped = base.OnDrop();
		if ( GetComponent<Rigidbody>() is { } body )
			body.Velocity = Vector3.Zero;

		return dropped;
	}
}

/// <summary>
/// A gun's model: its reload clip takes as long as the reload does, and its
/// shells come out when its clip works the pump or bolt. Written by toolgun
/// for the guns it bakes.
/// </summary>
public sealed class ToolgunGunModel : BaseWeaponModel
{
	/// <summary>
	/// Seconds from a shot to its shell.
	/// </summary>
	[Property] public float ShellDelay { get; set; }

	/// <summary>
	/// How long the reload clip is, in seconds. 0 leaves its speed alone.
	/// </summary>
	[Property] public float ReloadLength { get; set; }

	TimeUntil _shell;
	bool _shellDue;

	/// <summary>
	/// The next reload takes this many seconds.
	/// </summary>
	public void Pace( float seconds )
	{
		if ( ReloadLength > 0 && seconds > 0 )
			Renderer?.Set( "speed_reload", (ReloadLength / seconds).Clamp( 0.1f, 4f ) );
	}

	public override void OnAttack( Vector3? hitPoint = null, Vector3? origin = null )
	{
		if ( ShellDelay <= 0 || EjectBrass is not { } shell )
		{
			base.OnAttack( hitPoint, origin );
			return;
		}

		// The last one is out before the next shot.
		if ( _shellDue )
			DoEjectBrass();

		EjectBrass = null;
		base.OnAttack( hitPoint, origin );
		EjectBrass = shell;
		_shell = ShellDelay;
		_shellDue = true;
	}

	protected override void OnUpdate()
	{
		if ( !_shellDue || !_shell )
			return;

		_shellDue = false;
		DoEjectBrass();
	}
}

/// <summary>
/// A melee weapon: swings in turn, a heavy attack on a click of the right
/// mouse button and a block while it is held down, and a look at the weapon
/// on the reload key. Each surface's own marks where a swing lands, blood on
/// flesh, with the surface's sound of a hard knock rather than of a bullet.
/// Written by toolgun for the melee weapons it bakes.
/// </summary>
public sealed class ToolgunMeleeWeapon : ToolgunWeapon, Component.IDamageable.IEvents
{
	/// <summary>
	/// Seconds until the next attack after one that hit nothing.
	/// </summary>
	[Property] public float MissDelay { get; set; } = 0.4f;

	/// <summary>
	/// What a heavy attack does. 0 for no heavy attack.
	/// </summary>
	[Property] public float HeavyDamage { get; set; } = 30f;

	/// <summary>
	/// Seconds until the next attack after a heavy one.
	/// </summary>
	[Property] public float HeavyDelay { get; set; } = 1f;

	/// <summary>
	/// The share of a hit from the front that a block takes, 0 to 1. 0 for no
	/// block. It counts for whatever announces its damage before it takes it,
	/// as sandbox's players do.
	/// </summary>
	[Property, Range( 0, 1 )] public float BlockedShare { get; set; } = 0.6f;

	/// <summary>
	/// Held up against a hit.
	/// </summary>
	[Sync] public bool IsBlocking { get; set; }

	// A right click no longer than this is a heavy attack, not a block.
	const float ClickTime = 0.2f;

	TimeSince _swung = 10;

	// The right mouse button, followed here: what it did since the last look.
	TimeSince _raised = 10;
	bool _down, _pressed, _released;

	/// <summary>
	/// The holder's arms are in a swing.
	/// </summary>
	public bool IsSwinging => _swung < 0.8f;

	/// <summary>
	/// Whether the attack being shown is a heavy one, for the view model.
	/// </summary>
	internal bool IsHeavy { get; private set; }

	protected override void Think()
	{
		base.Think();
		var down = Input.Down( "attack2" );
		_pressed = down && !_down;
		_released = !down && _down;
		_down = down;
		if ( IsListOpen )
			_pressed = _released = false;
		if ( _pressed )
			_raised = 0;

		var ready = NextPrimaryFire <= 0;
		var blocking = !IsListOpen && BlockedShare > 0 && ready && down && (HeavyDamage <= 0 || _raised > ClickTime);
		if ( blocking != IsBlocking )
		{
			IsBlocking = blocking;
			Model?.Block( blocking );
		}

		if ( ready && !blocking && ReloadTapped )
			Model?.Inspect();
	}

	ToolgunMeleeModel Model => ViewModel?.GetComponentInChildren<ToolgunMeleeModel>();

	protected override void OnHolstered()
	{
		IsBlocking = _down = false;
		base.OnHolstered();
	}

	// Nothing to reload: the key looks at the weapon.
	protected override bool WantsReload() => false;

	protected override bool WantsSecondaryAttack()
	{
		if ( HeavyDamage <= 0 )
			return false;

		return BlockedShare > 0 ? _released && _raised <= ClickTime : _pressed;
	}

	public override bool CanPrimaryAttack() => !IsBlocking && base.CanPrimaryAttack();

	public override bool CanSecondaryAttack() => !IsBlocking && NextPrimaryFire <= 0 && base.CanSecondaryAttack();

	public override void PrimaryAttack() => Swing( false );

	public override void SecondaryAttack() => Swing( true );

	void Swing( bool heavy )
	{
		var reach = Ballistics;
		var hits = ShootBullets( 1, Vector2.Zero, reach.Range, reach.Radius, heavy ? HeavyDamage : reach.Damage, heavy ? reach.Force * 2 : reach.Force );
		var hit = hits.Length > 0 ? hits[0] : default;

		SetNextFire( heavy ? HeavyDelay : hit.Hit ? PrimaryDelay : MissDelay );
		TimeSinceShoot = 0;

		IsHeavy = heavy;
		ShootEffects( new ShotEffect( hit.EndPosition, hit.Hit, hit.Normal, hit.GameObject, hit.Surface ) );
	}

	void Component.IDamageable.IEvents.OnDamaging( Component.IDamageable.DamageEvent e )
	{
		if ( !IsBlocking || BlockedShare <= 0 || Holder?.GameObject is not { } holder || e.Victim != holder )
			return;

		// A fall has no attacker, and a hit from behind meets no block.
		var from = e.DamageInfo?.Attacker;
		if ( !from.IsValid() || from == holder )
			return;

		var facing = Owner.IsValid() ? Owner.EyeTransform.Rotation.Forward : holder.WorldRotation.Forward;
		if ( facing.WithZ( 0 ).Normal.Dot( (from.WorldPosition - holder.WorldPosition).WithZ( 0 ).Normal ) < 0.3f )
			return;

		e.AcceptedDamage *= 1 - BlockedShare.Clamp( 0, 1 );
	}

	// Straight ahead first, on the hitboxes and not the capsule a character
	// walks in, which has no flesh; the width of the swing finds the rest.
	protected override SceneTrace BulletTrace( Ray ray, float distance, float radius )
	{
		var straight = base.BulletTrace( ray, distance, 0 ).WithoutTags( "playercontroller" );
		return straight.Run().Hit ? straight : straight.Radius( radius );
	}

	protected override void OnShootEffects( ShotEffect shot )
	{
		_swung = 0;
		Model?.Met( shot.Hit && shot.HitObject.IsValid() );
		base.OnShootEffects( shot );
	}

	protected override void OnShootImpact( in ShotEffect shot )
	{
		if ( !shot.Hit || !shot.Surface.IsValid() )
			return;

		var sound = shot.Surface.SoundCollection.ImpactHard ?? shot.Surface.GetBaseSurface()?.SoundCollection.ImpactHard;
		if ( sound.IsValid() )
			Sound.Play( sound, shot.HitPosition );

		ImpactPrefab( shot.HitObject, shot.Surface, shot.HitPosition, shot.Normal, GetShotDirection( shot ) );
	}
}

/// <summary>
/// A melee weapon in its player's hands: its swings in turn, another clip for
/// one that meets something, the heavy attack, the block and the look at it.
/// Written by toolgun for the melee weapons it bakes.
/// </summary>
public sealed class ToolgunMeleeModel : BaseWeaponModel
{
	/// <summary>
	/// The swings of the view model's graph, first in its attack_variant.
	/// </summary>
	[Property] public int Swings { get; set; } = 1;

	/// <summary>
	/// Whether each swing has a clip for a hit, after the swings in attack_variant.
	/// </summary>
	[Property] public bool HasHits { get; set; }

	/// <summary>
	/// Whether the graph has a heavy attack.
	/// </summary>
	[Property] public bool HasHeavy { get; set; }

	// The next attack within this time follows on from the last one.
	const float ComboTime = 1.5f;

	int _swing;
	bool _hit;
	TimeSince _last = 100;

	public override void OnAttack( Vector3? hitPoint = null, Vector3? origin = null )
	{
		if ( !Renderer.IsValid() )
			return;

		var weapon = GetComponentInParent<ToolgunMeleeWeapon>();
		var heavy = HasHeavy && weapon is { IsHeavy: true };
		_swing = _last > ComboTime ? 0 : (_swing + 1) % int.Max( Swings, 1 );
		_last = 0;

		var hit = HasHits && _hit;
		Renderer.Set( "attack_variant", heavy ? (hit ? 1 : 0) : hit ? Swings + _swing : _swing );
		Renderer.Set( heavy ? "b_attack2" : "b_attack", true );
	}

	/// <summary>
	/// Whether the attack about to be shown met something.
	/// </summary>
	public void Met( bool hit ) => _hit = hit;

	public void Block( bool on ) => Renderer?.Set( "b_block", on );

	public void Inspect() => Renderer?.Set( "b_inspect", true );
}

/// <summary>
/// Where on a gun an attachment goes.
/// </summary>
public enum ToolgunSlot
{
	Sight,
	Muzzle,
	Underbarrel,
	Side,
	Magazine
}

/// <summary>
/// What an attachment does besides changing the gun's numbers.
/// </summary>
public enum ToolgunEffect
{
	None,
	Dot,
	Cross,
	Silencer,
	Laser,
	Flashlight
}

/// <summary>
/// What is drawn in the lens of a sight with a picture of its own.
/// </summary>
public enum ToolgunReticle
{
	/// <summary>Posts and fine lines, or a dot alone in a dot sight.</summary>
	Standard,
	Dot,
	Cross,
	MilDots,
	Circle,
	Chevron,
	Image
}

/// <summary>
/// Something that can be fitted to a <see cref="ToolgunGun"/>: its model, its
/// place on the gun and what it changes, as shares of the gun's own numbers.
/// </summary>
public sealed class ToolgunAttachment
{
	[KeyProperty] public string Name { get; set; }
	[KeyProperty] public ToolgunSlot Slot { get; set; }
	public ToolgunEffect Effect { get; set; }

	/// <summary>
	/// On the gun when it is picked up.
	/// </summary>
	public bool Fitted { get; set; }

	public Model Model { get; set; }
	public Vector3 Position { get; set; }
	public Angles Angles { get; set; }

	/// <summary>
	/// Its front end, on its model: where a light shines from and a silencer ends.
	/// </summary>
	public Vector3 Front { get; set; }

	/// <summary>
	/// What is looked through while aiming, on the gun, and how far from the eye.
	/// </summary>
	public Vector3 SightPoint { get; set; }
	public float SightDistance { get; set; } = 10f;

	/// <summary>
	/// The glass of a sight that shows its magnified picture in its own lens,
	/// where that is on its model and half its width. Null for a sight that
	/// is looked through over the whole screen.
	/// </summary>
	public Model Lens { get; set; }
	public Vector3 LensPosition { get; set; }
	public float LensRadius { get; set; } = 0.6f;

	/// <summary>
	/// The lens's outline for its dark rim: half its width and height against
	/// the greater of them, and how square it is, 2 for a round one.
	/// </summary>
	public Vector3 LensShape { get; set; } = new( 1, 1, 2 );

	/// <summary>
	/// What is drawn in the lens. Its picture is ReticleImage's for Image; its
	/// size and lines are against the standard ones.
	/// </summary>
	public ToolgunReticle Reticle { get; set; }
	public Texture ReticleImage { get; set; }
	public float ReticleSize { get; set; } = 1f;
	public float ReticleLine { get; set; } = 1f;

	/// <summary>
	/// How dark the lens's edge is: 0 clear, 1 as a scope's, up to 2 closing in.
	/// </summary>
	[Range( 0, 2 )] public float RimDarkness { get; set; } = 1f;

	/// <summary>
	/// What the glass lets through.
	/// </summary>
	public Color GlassTint { get; set; } = Color.White;

	/// <summary>
	/// The lens brightens the dark, in NightColor or along NightImage, a ramp
	/// from dark to bright. NightBrightness is times the light there is, a
	/// contrast of 1 leaves it as it is, and grain goes from 0 to 1.
	/// </summary>
	public bool NightVision { get; set; }
	public Color NightColor { get; set; } = new( 0.22f, 1f, 0.3f );
	public float NightBrightness { get; set; } = 24f;
	public float NightContrast { get; set; } = 1f;
	[Range( 0, 1 )] public float NightGrain { get; set; }
	public Texture NightImage { get; set; }

	/// <summary>
	/// Heard for the gun's shots while it is on, or null for the gun's own.
	/// </summary>
	public SoundEvent ShotSound { get; set; }

	public Color Color { get; set; } = Color.Red;
	public float Zoom { get; set; } = 1f;
	public float Damage { get; set; } = 1f;
	public float Range { get; set; } = 1f;
	public float Spread { get; set; } = 1f;
	public float Bloom { get; set; } = 1f;
	public float Delay { get; set; } = 1f;
	public float Clip { get; set; } = 1f;
	public float Reload { get; set; } = 1f;
	public float Deploy { get; set; } = 1f;
}

/// <summary>
/// A gun with attachments. The right mouse button aims it through its sight.
/// <see cref="Fit(string)"/> and <see cref="Take"/> change what is on it, and
/// so does the list of <see cref="ToolgunList"/> once a game turns it on. The
/// flashlight key turns its lights off and on, in a game that has one.
/// Written by toolgun for the guns it bakes with attachments.
/// </summary>
public sealed class ToolgunGun : ToolgunWeapon, PlayerController.IEvents
{
	[Property] public List<ToolgunAttachment> Attachments { get; set; } = new();

	/// <summary>
	/// The gun as its view model rests before the eye.
	/// </summary>
	[Property, Group( "Aiming" )] public Vector3 GunPosition { get; set; }
	[Property, Group( "Aiming" )] public Rotation GunRotation { get; set; } = Rotation.Identity;

	/// <summary>
	/// What the gun is aimed over with no sight on it, and how far from the eye.
	/// </summary>
	[Property, Group( "Aiming" )] public Vector3 SightPoint { get; set; }
	[Property, Group( "Aiming" )] public float SightDistance { get; set; } = 12f;
	[Property, Group( "Aiming" )] public float AimZoom { get; set; } = 1.15f;
	[Property, Group( "Aiming" )] public float AimTime { get; set; } = 0.16f;

	/// <summary>
	/// How much of the spread is left while aiming.
	/// </summary>
	[Property, Group( "Aiming" ), Range( 0, 1 )] public float AimSpread { get; set; } = 0.4f;

	/// <summary>
	/// The widest a sight's own picture is drawn, in pixels.
	/// </summary>
	[Property, Group( "Aiming" ), Range( 128, 2048 )] public int ScopeResolution { get; set; } = 1024;

	/// <summary>
	/// The numbers of the attachments that are on, in Attachments.
	/// </summary>
	[Sync] public string Fitted { get; set; }
	[Sync] public bool IsAiming { get; set; }
	[Sync] public bool LightsOn { get; set; } = true;

	string _applied;
	readonly HashSet<int> _on = new();
	(BallisticConfig Ballistics, float Delay, int Clip, float Reload, float Deploy, SoundEvent Sound)? _own;
	float _aim;

	bool _lightKey;

	readonly Dictionary<GameObject, Dictionary<int, GameObject>> _shown = new();
	readonly Dictionary<BaseWeaponModel, GameObject> _flashes = new();

	// Each lamp and laser's light by its model: its own object, so that a
	// scope's picture, which leaves the view model out, has it too.
	readonly Dictionary<GameObject, GameObject> _lights = new();
	readonly Dictionary<ModelRenderer, (bool Game, bool Overlay)> _hidden = new();

	/// <summary>
	/// What is fitted in a place, or null.
	/// </summary>
	public ToolgunAttachment FittedIn( ToolgunSlot slot )
	{
		foreach ( var i in _on )
		{
			if ( Attachments[i].Slot == slot )
				return Attachments[i];
		}

		return null;
	}

	/// <summary>
	/// Fits an attachment by its name, in the place of what was there, or
	/// takes everything off a place with <see cref="Take"/>.
	/// </summary>
	public void Fit( string name )
	{
		var index = Attachments.FindIndex( x => x.Name == name );
		if ( index >= 0 )
			Fit( Attachments[index].Slot, index );
	}

	public void Take( ToolgunSlot slot ) => Fit( slot, -1 );

	void Fit( ToolgunSlot slot, int index )
	{
		var on = _on.Where( x => Attachments[x].Slot != slot ).ToList();
		if ( index >= 0 )
			on.Add( index );

		Fitted = string.Join( ",", on.OrderBy( x => x ) );
		Apply();
	}

	protected override void OnStart()
	{
		base.OnStart();
		if ( !IsProxy && Fitted is null )
		{
			var places = new HashSet<ToolgunSlot>();
			Fitted = string.Join( ",", Enumerable.Range( 0, Attachments.Count ).Where( x => Attachments[x].Fitted && places.Add( Attachments[x].Slot ) ) );
		}

		Apply();
	}

	// The gun's numbers with what is on it, from its own each time.
	void Apply()
	{
		if ( _applied == Fitted )
			return;

		_applied = Fitted;
		_on.Clear();
		foreach ( var part in (Fitted ?? "").Split( ',', System.StringSplitOptions.RemoveEmptyEntries ) )
		{
			if ( int.TryParse( part, out var i ) && i >= 0 && i < Attachments.Count )
				_on.Add( i );
		}

		_own ??= (Ballistics, PrimaryDelay, ClipMaxSize, ReloadTime, DeployTime, AttackSound);
		var own = _own.Value;
		var shot = own.Ballistics;
		float delay = own.Delay, clip = own.Clip, reload = own.Reload, deploy = own.Deploy;
		foreach ( var i in _on )
		{
			var a = Attachments[i];
			shot = shot with { Damage = shot.Damage * a.Damage, Range = shot.Range * a.Range, SpreadBase = shot.SpreadBase * a.Spread, SpreadGrowth = shot.SpreadGrowth * a.Bloom };
			delay *= a.Delay;
			clip *= a.Clip;
			reload *= a.Reload;
			deploy *= a.Deploy;
		}

		Ballistics = shot;
		PrimaryDelay = delay;
		ClipMaxSize = int.Max( 1, clip.CeilToInt() );
		ReloadTime = reload;
		DeployTime = deploy;

		// The muzzle's sound before the others'.
		AttackSound = _on.Select( x => Attachments[x] )
			.Where( x => x.ShotSound is not null )
			.OrderBy( x => x.Slot == ToolgunSlot.Muzzle ? -1 : (int)x.Slot )
			.FirstOrDefault()?.ShotSound ?? own.Sound;
	}

	// Every player plays the shot with what is on the gun by then.
	protected override void OnShootEffects( ShotEffect shot )
	{
		Apply();
		base.OnShootEffects( shot );
	}

	// ---- the controls ----

	protected override void Think()
	{
		base.Think();
		IsAiming = Input.Down( "attack2" ) && !IsListOpen && !IsReloading;
		SpreadScale = IsAiming ? AimSpread : 1f;

		// Not every game has the key.
		var light = Input.Down( "Flashlight", false );
		if ( light && !_lightKey )
			LightsOn = !LightsOn;
		_lightKey = light;
	}

	protected override bool HasList => Attachments.Count > 0 || base.HasList;

	public override List<ToolgunListRow> ListRows()
	{
		var rows = Attachments.Select( x => x.Slot ).Distinct().OrderBy( x => x )
			.Select( x => new ToolgunListRow( x == ToolgunSlot.Underbarrel ? "Under barrel" : x.ToString(), FittedIn( x )?.Name, () => FitNext( x ) ) ).ToList();
		rows.AddRange( base.ListRows() );
		return rows;
	}

	/// <summary>
	/// Fits the place's next attachment, and nothing after the last one.
	/// </summary>
	public void FitNext( ToolgunSlot slot )
	{
		var choices = Enumerable.Range( 0, Attachments.Count ).Where( x => Attachments[x].Slot == slot ).ToList();
		var at = choices.FindIndex( x => _on.Contains( x ) );
		Fit( slot, at + 1 < choices.Count ? choices[at + 1] : -1 );
	}

	public override bool CanSecondaryAttack() => false;

	protected override bool WantsSecondaryAttack() => false;

	protected override void OnHolstered()
	{
		IsAiming = false;
		_aim = 0;
		DropPicture();
		SpreadScale = 1;
		base.OnHolstered();
	}

	// ---- aiming ----

	bool FirstPerson => Holder is PlayerController { ThirdPerson: false };

	protected override void ModifyCamera( CameraComponent camera, ref CameraView view )
	{
		_aim = (_aim + (IsAiming ? 1f : -1f) * Time.Delta / float.Max( AimTime, 0.01f )).Clamp( 0f, 1f );
		if ( !FirstPerson || _aim <= 0 )
			return;

		// Only the lens is magnified by a sight with a picture of its own.
		var sight = FittedIn( ToolgunSlot.Sight );
		if ( sight?.Lens is not null )
			return;

		var zoom = MathX.Lerp( 1f, float.Max( sight?.Zoom ?? AimZoom, 1f ), Smooth( _aim ) );
		view.FieldOfView = 2f * MathF.Atan( MathF.Tan( view.FieldOfView.DegreeToRadian() * 0.5f ) / zoom ).RadianToDegree();
	}

	// The view turns slower by as much as it is magnified.
	void PlayerController.IEvents.OnEyeAngles( ref Angles angles )
	{
		if ( !IsProxy && FirstPerson && _aim > 0 )
			angles *= 1f / MathX.Lerp( 1f, float.Max( FittedIn( ToolgunSlot.Sight )?.Zoom ?? AimZoom, 1f ), Smooth( _aim ) );
	}

	static float Smooth( float x ) => x * x * (3 - 2 * x);

	// Looking through a scope there is only its picture.
	bool Scoped => FirstPerson && _aim > 0.92f && FittedIn( ToolgunSlot.Sight ) is { Effect: ToolgunEffect.Cross, Lens: null };

	// The sight brought before the eye, the gun straight behind it.
	protected override void PlaceViewModel( CameraComponent camera, in CameraView view )
	{
		base.PlaceViewModel( camera, view );
		if ( !ViewModel.IsValid() || _aim <= 0 )
		{
			StopPicture();
			return;
		}

		var sight = FittedIn( ToolgunSlot.Sight );
		var point = sight?.SightPoint ?? SightPoint;
		var away = sight?.SightDistance ?? SightDistance;
		var straight = GunRotation.Inverse;
		var aimed = new Transform( new Vector3( away, 0, 0 ) - point - straight * GunPosition, straight );
		var share = Smooth( _aim );
		var local = new Transform( Vector3.Lerp( Vector3.Zero, aimed.Position, share ), Rotation.Slerp( Rotation.Identity, aimed.Rotation, share ) );
		ViewModel.WorldTransform = new Transform( view.Position, view.Rotation ).ToWorld( local );
		if ( sight?.Lens is not null && FirstPerson )
			DrawPicture( sight, camera, view );
		else
			StopPicture();
	}

	// ---- a sight's own picture ----

	CameraComponent _scope;
	Texture _picture;
	ModelRenderer _glass;

	// The sight's camera: at the eye, turned where the gun is aimed and as
	// narrow as the lens is wide there, by its zoom. It draws only what is
	// seen in the lens, and only while the sight is up.
	void DrawPicture( ToolgunAttachment sight, CameraComponent camera, in CameraView view )
	{
		if ( !_glass.IsValid() )
		{
			StopPicture();
			return;
		}

		var wide = MathF.Atan( sight.LensRadius / sight.SightDistance );
		var across = MathF.Tan( wide ) / MathF.Tan( view.FieldOfView.DegreeToRadian() * 0.5f ) * Screen.Width;
		var size = ((int)MathF.Ceiling( across / 64f ) * 64).Clamp( 128, int.Max( ScopeResolution, 128 ) );
		if ( !_picture.IsValid() || _picture.Width != size )
		{
			_picture?.Dispose();
			_picture = Texture.CreateRenderTarget().WithSize( size, size ).WithFormat( ImageFormat.RGBA16161616F ).WithInitialColor( Color.Black ).Create();
		}

		if ( !_scope.IsValid() )
		{
			var made = new GameObject( Scene, true, "scope camera" );
			made.Flags |= GameObjectFlags.NotSaved | GameObjectFlags.NotNetworked;
			_scope = made.AddComponent<CameraComponent>( false );
			_scope.IsMainCamera = false;
			// The screen it is shown on does that once, for all of it.
			_scope.EnablePostProcessing = false;
		}

		_scope.RenderTarget = _picture;
		_scope.RenderExcludeTags.SetFrom( camera.RenderExcludeTags );
		_scope.RenderExcludeTags.Add( "viewmodel" );
		_scope.RenderExcludeTags.Add( "viewer" );
		_scope.BackgroundColor = camera.BackgroundColor;
		_scope.ZNear = camera.ZNear;
		_scope.ZFar = camera.ZFar;
		_scope.FieldOfView = 2f * MathF.Atan( MathF.Tan( wide ) / float.Max( sight.Zoom, 1f ) ).RadianToDegree();
		_scope.WorldPosition = view.Position;
		_scope.WorldRotation = Rotation.LookAt( AimRay.Forward, view.Rotation.Up );
		_scope.Enabled = true;

		// The eye against the lens's axis, in its radii.
		var lens = _glass.WorldTransform;
		var eye = lens.Rotation.Inverse * (view.Position - lens.Position) / sight.LensRadius;
		var look = _glass.Attributes;
		look.Set( "ScopePicture", _picture );
		look.Set( "ScopeOn", ((_aim - 0.35f) / 0.4f).Clamp( 0f, 1f ) );
		look.Set( "ScopeReticle", (float)(sight.Reticle switch
		{
			ToolgunReticle.Standard => sight.Effect == ToolgunEffect.Cross ? 1 : 2,
			ToolgunReticle.Image when sight.ReticleImage is null => 0,
			_ => (int)sight.Reticle + 1
		}) );
		if ( sight.ReticleImage is not null )
			look.Set( "ScopeImage", sight.ReticleImage );
		look.Set( "ScopeSize", sight.ReticleSize );
		look.Set( "ScopeLine", sight.ReticleLine );
		look.Set( "ScopeRim", sight.RimDarkness );
		look.Set( "ScopeTint", new Vector3( sight.GlassTint.r, sight.GlassTint.g, sight.GlassTint.b ) );
		look.Set( "ScopeShape", sight.LensShape );
		look.Set( "NightVision", !sight.NightVision ? 0f : sight.NightImage is null ? 1f : 2f );
		if ( sight.NightVision )
		{
			look.Set( "NightColor", new Vector3( sight.NightColor.r, sight.NightColor.g, sight.NightColor.b ) );
			look.Set( "NightBrightness", sight.NightBrightness );
			look.Set( "NightContrast", sight.NightContrast );
			look.Set( "NightGrain", sight.NightGrain );
			if ( sight.NightImage is not null )
				look.Set( "NightRamp", sight.NightImage );
		}

		look.Set( "ScopeColor", new Vector3( sight.Color.r, sight.Color.g, sight.Color.b ) );
		look.Set( "ScopeShift", new Vector2( -eye.y, -eye.z ) * 0.5f );
		look.Set( "ScopePixel", 2f / float.Max( across, 1f ) );
	}

	void StopPicture()
	{
		if ( _scope.IsValid() && _scope.Enabled )
			_scope.Enabled = false;
		if ( _glass.IsValid() )
			_glass.Attributes.Set( "ScopeOn", 0f );
	}

	void DropPicture()
	{
		StopPicture();
		if ( _scope.IsValid() )
			_scope.GameObject.Destroy();
		_scope = null;
		_picture?.Dispose();
		_picture = null;
	}

	// ---- what is seen ----

	protected override void OnUpdate()
	{
		Apply();
		base.OnUpdate();
	}

	protected override void OnPreRender()
	{
		foreach ( var gone in _shown.Keys.Where( x => !x.IsValid() ).ToArray() )
			_shown.Remove( gone );
		foreach ( var gone in _lights.Where( x => !x.Key.IsValid() || !x.Key.Active ).ToArray() )
		{
			gone.Value?.Destroy();
			_lights.Remove( gone.Key );
		}

		foreach ( var gone in _flashes.Keys.Where( x => !x.IsValid() ).ToArray() )
			_flashes.Remove( gone );

		if ( ViewModel.IsValid() )
		{
			Show( ViewModel, FirstPerson );
			Hide( Scoped );
		}

		if ( WorldModel.IsValid() )
			Show( WorldModel, !FirstPerson || IsProxy );
		if ( !IsHeld && GetComponent<ToolgunHeldWeapon>()?.Model is { } lying && lying.IsValid() )
			Show( lying, true );
	}

	protected override void OnDestroy()
	{
		foreach ( var made in _shown.Values.SelectMany( x => x.Values ) )
			made?.Destroy();
		foreach ( var light in _lights.Values )
			light?.Destroy();
		DropPicture();
		base.OnDestroy();
	}

	// The view model out of sight, but still where it is: shots leave its
	// muzzle.
	void Hide( bool hide )
	{
		if ( hide == _hidden.Count > 0 )
			return;

		if ( hide )
		{
			foreach ( var part in ViewModel.GetComponentsInChildren<ModelRenderer>() )
			{
				_hidden[part] = (part.RenderOptions.Game, part.RenderOptions.Overlay);
				part.RenderOptions.Game = part.RenderOptions.Overlay = false;
			}

			return;
		}

		foreach ( var (part, was) in _hidden )
		{
			if ( !part.IsValid() )
				continue;

			part.RenderOptions.Game = was.Game;
			part.RenderOptions.Overlay = was.Overlay;
		}

		_hidden.Clear();
	}

	// The attachments on one model of the gun, where its own animation has
	// taken their places.
	void Show( GameObject gun, bool lit )
	{
		var body = gun.GetComponentsInChildren<SkinnedModelRenderer>().FirstOrDefault( x => !x.BoneMergeTarget.IsValid() && !x.GameObject.Tags.Has( "attachment" ) );
		if ( !body.IsValid() )
			return;

		if ( !_shown.TryGetValue( gun, out var made ) )
			_shown[gun] = made = new();

		foreach ( var (i, old) in made.ToArray() )
		{
			if ( _on.Contains( i ) && old.IsValid() )
				continue;

			old?.Destroy();
			made.Remove( i );
		}

		var silent = false;
		foreach ( var i in _on )
		{
			var a = Attachments[i];
			if ( body.GetAttachment( Point( a.Slot ) ) is not { } place )
				continue;

			if ( !made.TryGetValue( i, out var part ) )
				made[i] = part = Make( a, gun, body );

			part.WorldTransform = new Transform( place.PointToWorld( a.Position ), place.Rotation * a.Angles.ToRotation(), place.Scale );
			silent |= a.Effect == ToolgunEffect.Silencer;
			if ( a.Lens is not null && part.Children.FirstOrDefault( x => x.Name == "lens" ) is { } glass )
			{
				glass.WorldTransform = new Transform( part.WorldTransform.PointToWorld( a.LensPosition ), place.Rotation, place.Scale * a.LensRadius );
				if ( gun == ViewModel )
					_glass = glass.GetComponent<ModelRenderer>();
			}

			if ( a.Effect is ToolgunEffect.Laser or ToolgunEffect.Flashlight )
				Light( a, part, lit && LightsOn );
		}

		if ( gun.GetComponentInChildren<BaseWeaponModel>() is not { } model )
			return;

		// A silencer hides the flash, and shots leave the end of what is on
		// the muzzle.
		if ( silent && model.MuzzleEffect is not null )
		{
			_flashes[model] = model.MuzzleEffect;
			model.MuzzleEffect = null;
		}
		else if ( !silent && _flashes.Remove( model, out var flash ) )
		{
			model.MuzzleEffect = flash;
		}

		if ( FittedIn( ToolgunSlot.Muzzle ) is { } end && model.MuzzleGameObject.IsValid() && made.TryGetValue( Attachments.IndexOf( end ), out var tip ) )
			model.MuzzleGameObject.WorldPosition = tip.WorldTransform.PointToWorld( end.Front );
	}

	static string Point( ToolgunSlot slot ) => slot switch
	{
		ToolgunSlot.Sight => "at_sight",
		ToolgunSlot.Muzzle => "at_muzzle",
		ToolgunSlot.Underbarrel => "at_underbarrel",
		ToolgunSlot.Side => "at_side",
		_ => "at_magazine"
	};

	GameObject Make( ToolgunAttachment a, GameObject gun, ModelRenderer body )
	{
		var part = new GameObject( gun, true, a.Name );
		part.Flags |= GameObjectFlags.NotSaved | GameObjectFlags.NotNetworked;
		part.Tags.Add( "attachment" );
		var renderer = part.AddComponent<ModelRenderer>();
		renderer.Model = a.Model;
		renderer.RenderType = body.RenderType;
		renderer.RenderOptions.Game = body.RenderOptions.Game;
		renderer.RenderOptions.Overlay = body.RenderOptions.Overlay;

		if ( a.Lens is not null )
		{
			var glass = new GameObject( part, true, "lens" ).AddComponent<ModelRenderer>();
			glass.Model = a.Lens;
			glass.RenderType = ModelRenderer.ShadowRenderType.Off;
			glass.RenderOptions.Game = body.RenderOptions.Game;
			glass.RenderOptions.Overlay = body.RenderOptions.Overlay;
		}

		if ( a.Effect == ToolgunEffect.Flashlight )
		{
			var lamp = _lights[part] = new GameObject( GameObject, true, "light" );
			lamp.Flags |= GameObjectFlags.NotSaved | GameObjectFlags.NotNetworked;
			var light = lamp.AddComponent<SpotLight>();
			light.LightColor = a.Color * 6f;
			light.Radius = 1400;
			light.ConeInner = 12;
			light.ConeOuter = 26;
			light.Shadows = true;
		}
		else if ( a.Effect == ToolgunEffect.Laser )
		{
			var beam = _lights[part] = new GameObject( GameObject, true, "light" );
			beam.Flags |= GameObjectFlags.NotSaved | GameObjectFlags.NotNetworked;
			var line = beam.AddComponent<LineRenderer>();
			line.UseVectorPoints = true;
			line.VectorPoints = [Vector3.Zero, Vector3.Forward];
			line.Color = new Gradient( new Gradient.ColorFrame( 0, a.Color.WithAlpha( 0.35f ) ), new Gradient.ColorFrame( 1, a.Color.WithAlpha( 0.08f ) ) );
			line.Width = 0.12f;
			line.Opaque = false;
			line.Additive = true;
			line.CastShadows = false;
			var spot = new GameObject( beam, true, "spot" );
			var glow = spot.AddComponent<PointLight>();
			glow.LightColor = a.Color * 4f;
			glow.Radius = 10;
			glow.Shadows = false;
			var dot = spot.AddComponent<ModelRenderer>();
			dot.Model = Model.Load( "models/dev/sphere.vmdl" );
			dot.MaterialOverride = Material.Load( "materials/dev/primary_white_emissive.vmat" );
			dot.Tint = a.Color;
			dot.RenderType = ModelRenderer.ShadowRenderType.Off;
		}

		return part;
	}

	// A light shines at what the gun is aimed at, not past it.
	void Light( ToolgunAttachment a, GameObject part, bool on )
	{
		if ( !_lights.TryGetValue( part, out var light ) || !light.IsValid() )
			return;

		light.Enabled = on;
		if ( !on )
			return;

		var from = part.WorldTransform.PointToWorld( a.Front );
		light.WorldPosition = from;
		var aim = IsHeld ? AimRay : new Ray( from, part.WorldRotation.Forward );
		var hit = Scene.Trace.Ray( aim, 6000f ).IgnoreGameObjectHierarchy( Holder?.GameObject ?? GameObject ).WithoutTags( "playercontroller", "viewmodel" ).UseHitboxes().Run();
		var end = hit.EndPosition;
		light.WorldRotation = Rotation.LookAt( end - from );
		if ( a.Effect != ToolgunEffect.Laser )
			return;

		light.GetComponent<LineRenderer>().VectorPoints = [from, end];
		var spot = light.Children.FirstOrDefault( x => x.Name == "spot" );
		if ( !spot.IsValid() )
			return;

		// As big from afar as from near.
		var size = (0.0022f * (Scene.Camera?.WorldPosition.Distance( end ) ?? 100f)).Clamp( 0.1f, 6f );
		spot.Enabled = hit.Hit;
		spot.WorldPosition = end + hit.Normal * 0.3f;
		spot.WorldScale = size / 32f;
		spot.GetComponent<PointLight>().Radius = 10f + size * 4f;
	}

	// ---- the screen ----

	public override void DrawHud( Painter painter, Vector2 crosshair )
	{
		if ( !IsAiming || !FirstPerson )
		{
			base.DrawHud( painter, crosshair );
			return;
		}

		// A lens has its own reticle.
		if ( _aim < 0.9f || FittedIn( ToolgunSlot.Sight ) is not { Lens: null } sight )
			return;

		using var scope = painter.Scope();
		if ( sight.Effect == ToolgunEffect.Dot )
		{
			painter.Stroke = Stroke.None;
			painter.Fill = sight.Color.WithAlpha( 0.25f );
			painter.Circle( crosshair, 6f );
			painter.Fill = sight.Color;
			painter.Circle( crosshair, 2.5f );
		}
		else if ( sight.Effect == ToolgunEffect.Cross )
		{
			// The scope's picture: dark all round, a line at its edge.
			if ( !Scoped )
				return;

			var reach = Screen.Height * 0.44f;
			var dark = Screen.Width;
			painter.Fill = Color.Transparent;
			painter.Stroke = Stroke.Solid( Color.Black, dark );
			painter.Circle( crosshair, reach + dark * 0.5f );
			painter.Stroke = Stroke.Solid( Color.Black.WithAlpha( 0.85f ), 1.5f );
			painter.Line( crosshair - new Vector2( reach, 0 ), crosshair - new Vector2( 5, 0 ) );
			painter.Line( crosshair + new Vector2( 5, 0 ), crosshair + new Vector2( reach, 0 ) );
			painter.Line( crosshair + new Vector2( 0, 5 ), crosshair + new Vector2( 0, reach ) );
			painter.Stroke = Stroke.None;
			painter.Fill = sight.Color;
			painter.Circle( crosshair, 1.5f );
		}
	}
}

/// <summary>
/// Shows a weapon's own model only while nobody holds it, and puts its
/// holder's left hand on it while somebody does. Written by toolgun for the
/// weapons it bakes with stats.
/// </summary>
public sealed class ToolgunHeldWeapon : Component
{
	/// <summary>
	/// The model the weapon lies in the world with.
	/// </summary>
	[Property] public GameObject Model { get; set; }

	/// <summary>
	/// Whether the left hand holds the weapon too.
	/// </summary>
	[Property] public bool LeftHand { get; set; }

	SkinnedModelRenderer _holder;

	protected override void OnEnabled() => Refresh();

	protected override void OnUpdate() => Refresh();

	protected override void OnDisabled() => Release();

	void Refresh()
	{
		if ( GetComponent<BaseCombatWeapon>() is not { } weapon )
			return;

		if ( Model.IsValid() )
			Model.Enabled = !weapon.IsHeld;

		// A reload and a swing move the left hand themselves.
		var free = weapon.IsReloading || weapon is ToolgunMeleeWeapon { IsSwinging: true } or ToolgunThrowable;
		var place = LeftHand && !free && weapon.WorldModel.IsValid() ? weapon.WorldModel.Children.FirstOrDefault( x => x.Name == "model" )?.Children.FirstOrDefault( x => x.Name == "ik_hand_L" ) : null;
		var holder = place.IsValid() && CanReach( weapon.HolderRenderer, place.WorldPosition ) ? weapon.HolderRenderer : null;

		if ( _holder != holder )
			Release();

		if ( !holder.IsValid() )
			return;

		_holder = holder;
		if ( holder.Animation?.Graph is not null )
		{
			holder.Animation.Parameters.TrySet( "ik.hand_left", holder.WorldTransform.ToLocal( place.WorldTransform ) );
			holder.Animation.Parameters.TrySet( "ik.hand_left.enabled", true );
		}
		else
		{
			holder.SetIk( "hand_left", place.WorldTransform );
		}
	}

	// Past the arm's length, as on a character the weapon was not baked for,
	// the hand is better left to the pose than pulled off the arm.
	static bool CanReach( SkinnedModelRenderer body, Vector3 place )
	{
		if ( !body.IsValid() )
			return false;
		if ( !body.TryGetBoneTransform( "arm_upper_L", out var shoulder ) || !body.TryGetBoneTransform( "arm_lower_L", out var elbow ) || !body.TryGetBoneTransform( "hand_L", out var hand ) )
			return true;

		return shoulder.Position.Distance( place ) < shoulder.Position.Distance( elbow.Position ) + elbow.Position.Distance( hand.Position );
	}

	void Release()
	{
		if ( _holder.IsValid() && _holder.Animation?.Graph is not null )
			_holder.Animation.Parameters.TrySet( "ik.hand_left.enabled", false );
		else if ( _holder.IsValid() )
			_holder.ClearIk( "hand_left" );

		_holder = null;
	}
}
`

// The sounds the weapon's component plays, and the looks it changes between.
@(private = "file")
weapon_heard_set :: proc(b: ^Bake, c: ^jsondoc.Object) {
	setup := &b.session.setup
	attack := weapon.is_firearm(setup.type) ? b.sounds[.Fire] : setup.type == .Throwable ? b.sounds[.Throw] : b.sounds[.Swing]
	for pair in ([4][2]string{{"AttackSound", attack}, {"DryFireSound", b.sounds[.Dry]}, {"DrawSound", b.sounds[.Draw]}, {"RoundSound", b.sounds[.Round_In]}}) {
		if pair[1] != "" {
			jsondoc.set(c, pair[0], pair[1])
		}
	}
	reload := make(jsondoc.Array)
	add :: proc(list: ^jsondoc.Array, sound: string, time: f32) {
		o := make(jsondoc.Object)
		jsondoc.set(&o, "Sound", sound)
		jsondoc.set(&o, "Time", jsondoc.Number(num(time)))
		append(list, o)
	}
	if b.sounds[.Reload] != "" {
		// One sound for all of it: its parts would be heard twice.
		add(&reload, b.sounds[.Reload], 0)
	} else {
		moments := weapon_reload_moments(b.session)
		parts := weapon.RELOAD_SOUNDS
		slice.sort_by_with_data(parts[:], proc(x, y: type_of(weapon.RELOAD_SOUNDS[0]), data: rawptr) -> bool {
			moments := (^[weapon.Sound_Action]f32)(data)
			return moments[x.action] < moments[y.action]
		}, &moments)
		for part in parts {
			if b.sounds[part.action] != "" {
				add(&reload, b.sounds[part.action], moments[part.action])
			}
		}
	}
	if len(reload) > 0 {
		jsondoc.set(c, "ReloadSounds", reload)
	}
	if len(b.skins) == 0 {
		return
	}
	names := make(jsondoc.Array)
	append(&names, string(weapon.SKIN_OWN))
	first := ""
	for skin in b.skins {
		append(&names, skin.name)
		if i := weapon.skin_index(setup.skins[:], skin.name); i >= 0 && setup.skins[i].first {
			first = skin.name
		}
	}
	jsondoc.set(c, "Skins", names)
	jsondoc.set(c, "Skin", first)
}

// When in a reload each of its parts is heard, by the clip the player sees.
weapon_reload_moments :: proc(session: ^Weapon_Session) -> [weapon.Sound_Action]f32 {
	return weapon.sound_moments(session.arms != nil ? session.arms.events[:] : session.setup.events[:])
}

// How s&box names the way a weapon of the type is carried.
@(private = "file")
weapon_hold_name :: proc(setup: ^weapon.Weapon_Setup) -> string {
	switch weapon.effective_hold_type(setup) {
	case 1: return "pistol"
	case 3: return "shotgun"
	case 4: return setup.type == .Throwable ? "throwable" : "item"
	case 5: return "fists"
	case 6: return setup.use_support_hand ? "melee_two_handed" : "melee"
	case 7: return "shoulder"
	}
	return setup.type == .Smg ? "smg" : "rifle"
}

// The weapon itself: a component of ToolgunWeapon.cs with the stat sheet, the
// baked view and world models, and a body to lie in the world with. A melee
// weapon's swing is a gun's attack, short, thick and free.
@(private = "file")
weapon_item_prefab :: proc(b: ^Bake, attached, sounds, lenses: []string, images: []Lens_Images) -> string {
	session, result, name := b.session, b.result, b.name
	prefab := result.weapon_prefab
	setup := &session.setup
	s := weapon.setup_stats(setup)
	gun, thrown := weapon.is_firearm(setup.type), setup.type == .Throwable
	number :: proc(v: f32) -> jsondoc.Value {return jsondoc.Number(num(v))}
	parts := gun ? weapon_attachments_json(session, attached, sounds, lenses, images) : nil
	c := component(guid(prefab, "weapon"), len(parts) > 0 ? "ToolgunGun" : gun ? "ToolgunWeapon" : thrown ? "ToolgunThrowable" : "ToolgunMeleeWeapon")
	weapon_heard_set(b, &c)
	if len(parts) > 0 {
		// The gun as its view model rests before the eye, and what it is
		// aimed over with no sight on it.
		eye, _, _ := weapon_eye(session)
		rest := weapon.inverse(eye)
		line := weapon.gun_sight_line(session.analysis, &session.mounts)
		three :: proc(v: weapon.Vec3) -> string {return strings.concatenate({num(v.x), ",", num(v.y), ",", num(v.z)})}
		jsondoc.set(&c, "Attachments", parts)
		jsondoc.set(&c, "GunPosition", three(rest.pos))
		jsondoc.set(&c, "GunRotation", strings.concatenate({num(rest.rot.x), ",", num(rest.rot.y), ",", num(rest.rot.z), ",", num(rest.rot.w)}))
		jsondoc.set(&c, "SightPoint", three(line))
		jsondoc.set(&c, "SightDistance", number(weapon_sight_distance(session, line, .None)))
	}
	jsondoc.set(&c, "DisplayName", setup.name)
	jsondoc.set(&c, "DisplayIcon", image_texture(result.icon))
	slot, order, value := weapon.inventory_place(setup.type)
	jsondoc.set(&c, "PreferredSlot", jsondoc.Number(fmt.tprintf("%d", slot)))
	jsondoc.set(&c, "SlotOrder", jsondoc.Number(fmt.tprintf("%d", order)))
	jsondoc.set(&c, "Value", jsondoc.Number(fmt.tprintf("%d", value)))
	jsondoc.set(&c, "PrimaryDelay", number(s[.Delay]))
	jsondoc.set(&c, "PrimaryAutomatic", s[.Automatic] > 0)
	jsondoc.set(&c, "DeployTime", number(s[.Deploy]))
	shot := make(jsondoc.Object)
	jsondoc.set(&shot, "Damage", number(s[.Damage]))
	jsondoc.set(&shot, "Pellets", number(gun ? s[.Pellets] : 1))
	jsondoc.set(&shot, "Range", number(s[.Range]))
	jsondoc.set(&shot, "Radius", number(s[.Radius]))
	jsondoc.set(&shot, "Force", number(s[.Force]))
	jsondoc.set(&shot, "SpreadBase", strings.concatenate({num(s[.Spread_Wide]), ",", num(s[.Spread_Tall])}))
	jsondoc.set(&shot, "SpreadGrowth", strings.concatenate({num(s[.Bloom]), ",", num(s[.Bloom])}))
	jsondoc.set(&shot, "SpreadRecovery", number(s[.Recovery]))
	jsondoc.set(&c, "Ballistics", shot)
	jsondoc.set(&c, "AttackDamageTags", string(gun ? "bullet" : thrown ? "" : "melee"))
	jsondoc.set(&c, "UsesAmmo", gun || thrown)
	if thrown {
		// One in the hand at a time, the rest in reserve.
		jsondoc.set(&c, "UsesClips", false)
		jsondoc.set(&c, "StartingAmmo", number(max(s[.Reserve], 1)))
		jsondoc.set(&c, "PrimaryAmmoType", result.ammo)
		throwable_set(b, &c, result.thrown)
	} else if setup.type == .Melee {
		jsondoc.set(&c, "MissDelay", number(s[.Miss_Delay]))
		jsondoc.set(&c, "HeavyDamage", number(s[.Heavy_Damage]))
		jsondoc.set(&c, "HeavyDelay", number(s[.Heavy_Delay]))
		jsondoc.set(&c, "BlockedShare", number(s[.Block] / 100))
	} else if !gun {
		// Fists have the one attack.
		jsondoc.set(&c, "MissDelay", number(s[.Delay]))
		jsondoc.set(&c, "HeavyDamage", jsondoc.Number("0"))
		jsondoc.set(&c, "BlockedShare", jsondoc.Number("0"))
	}
	if gun {
		jsondoc.set(&c, "UsesClips", true)
		jsondoc.set(&c, "ClipMaxSize", number(s[.Clip]))
		jsondoc.set(&c, "StartingAmmo", number(s[.Reserve]))
		jsondoc.set(&c, "PrimaryAmmoType", result.ammo)
		jsondoc.set(&c, "ReloadTime", number(s[.Reload]))
		jsondoc.set(&c, "IncrementalReloading", s[.One_By_One] > 0)
	}
	jsondoc.set(&c, "ViewModelPrefab", prefab_reference(result.fp_prefab))
	jsondoc.set(&c, "WorldModelPrefab", prefab_reference(result.prefab))
	jsondoc.set(&c, "HoldType", weapon_hold_name(setup))
	jsondoc.set(&c, "Handedness", string(setup.use_support_hand || weapon.throw_in_fingers(setup) ? "Both" : "Right"))
	collider := component(guid(prefab, "collider"), "Sandbox.ModelCollider")
	jsondoc.set(&collider, "Model", result.model)
	model_go, model_id := guid(prefab, "standalone"), guid(prefab, "standalone renderer")
	held := component(guid(prefab, "held model"), "ToolgunHeldWeapon")
	jsondoc.set(&held, "LeftHand", setup.use_support_hand && session.grip.left != nil)
	jsondoc.set(&held, "Model", reference("gameobject", model_go))
	components := make(jsondoc.Array)
	append(&components, c, collider, component(guid(prefab, "body"), "Sandbox.Rigidbody"), held)
	model := make(jsondoc.Array)
	lying := weapon_model_component(b, prefab, model_go, model_id, {})
	jsondoc.set(&lying, "ShellEjectGameObject", nil)
	append(&model, renderer(model_id, result.model, {}), lying)
	children := make(jsondoc.Array)
	append(&children, game_object(model_go, "model", weapon.XFORM_IDENTITY, model, make(jsondoc.Array)))
	// Frames the picture the engine draws itself, as the spawn menu's is.
	view := setup.thumbnail.views[.Menu]
	camera := component(guid(prefab, "thumbnail"), "Sandbox.ThumbnailCamera")
	jsondoc.set(&camera, "FieldOfView", jsondoc.Number("12"))
	jsondoc.set(&camera, "FitToBounds", true)
	jsondoc.set(&camera, "Padding", number(weapon.THUMBNAIL_PADDING))
	jsondoc.set(&camera, "Zoom", number(clamp(view[.Zoom], 1, 3)))
	jsondoc.set(&camera, "Focus", strings.concatenate({num(-view[.Across]), ",", num(-view[.Up])}))
	cameras := make(jsondoc.Array)
	append(&cameras, camera)
	forward, _, _ := weapon.thumbnail_axes(view)
	append(&children, game_object(guid(prefab, "thumbnail camera"), "Thumbnail Camera", {forward * -60, weapon.thumbnail_rotation(view)}, cameras, make(jsondoc.Array)))
	menu := strings.concatenate({weapon.setup_category(setup), "/", setup.name}, context.temp_allocator)
	return prefab_document(game_object(guid(prefab, "root"), name, weapon.XFORM_IDENTITY, components, children), menu)
}

// The setup check's lines with their severity, for the CLI and window.
weapon_check_text :: proc(c: weapon.Check_Result) -> string {
	return fmt.tprintf("%v %s: %s", c.severity, c.name, c.message)
}
