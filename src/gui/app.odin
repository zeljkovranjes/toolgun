package main

import "base:runtime"
import "core:path/filepath"
import "core:strings"
import "core:sync"

import sdl "vendor:sdl3"

import "../domain"
import "../jsondoc"
import "../presenters"
import "../usecases"
import clay "../vendor/clay"

Screen :: enum {
	// The first screen: drop a project, make one or open one.
	Home,
	Projects,
	Project,
	Doctor,
	Install,
	New_Project,
	// The tools users turn on, and where they open.
	Tools,
	Settings,
}

App :: struct {
	services:   usecases.Services,
	screen:     Screen,
	// Where the back link of Project and New project goes.
	back:       Screen,
	// The install in use: the lookup's first, or the one chosen. Kept in the
	// window's own memory, as jobs come and go.
	engine:     Maybe(domain.Engine),
	install:    Install_State,
	doctor:     Doctor_State,
	projects:   Projects_State,
	project:    Project_State,
	new:        New_Project_State,
	update:     Update_Modal,
	self_update: Toolgun_Update,
	retarget:   Retarget_State,
	rigger:     Rigger_State,
	arm:        Arm_State,
	anim_check: Anim_Check_State,
	weapon:     Weapon_State,
	hold:       Hold_State,
	send:       Send_State,
	ragdoll:    Ragdoll_State,
	sway:       Sway_State,
	lod:        Lod_State,
	gibs:  Gibs_State,
	converter:  Converter_State,
	motion:     Motion_State,
	// An s&box editor is running, so the MotionBricks editor has something to
	// connect to, and when that was last looked up.
	motion_editor: bool,
	motion_looked: u64,
	material:   Material_State,
	unity:      Unity_State,
	unreal:     Unreal_State,
	godot:      Godot_State,
	asset_check: Asset_Check_State,
	shader:     Shader_State,
	face:       Face_State,
	publish:    Publish_State,
	setup:      Setup_Modal,
	hook:       Hook_State,
	// The window's own settings, apart from the CLI's (rule CL6).
	gui:        jsondoc.Object,
}

app: App

app_start :: proc(services: usecases.Services) {
	app.services = services
	gui_settings_load()
	toolgun_update_start()
	install_start()
	projects_start()
	// The front page shows whether the install is up to date, from Doctor's report.
	doctor_run()
}

// Whether any job runs, so the loop wakes for busy text.
app_busy :: proc() -> bool {
	// Busy text belongs to the window doing the work. In particular, playing
	// a preview must not present every other window at the playback rate.
	closing := rigger_collect_closed()
	retiring := jobs_collect()
	windows[.Main].busy = jobs_busy(
		app.install.lookup,
		app.install.using_job,
		app.install.branches_job,
		app.doctor.local,
		app.projects.listing,
		app.projects.recent_job,
		app.project.loading,
		app.project.opening,
		app.project.moving,
		app.new.creating,
		app.self_update.check,
		app.self_update.download,
		app.update.targets_job,
		app.update.running,
		app.hook.job,
		app.setup.plan_job,
		app.setup.running,
		app.doctor.move_plan,
		app.doctor.moving,
	)
	windows[.Retarget].busy = retarget_busy()
	windows[.Rigger].busy = rigger_busy()
	windows[.Arm].busy = arm_busy()
	windows[.Anim_Check].busy = anim_check_busy()
	windows[.Weapon].busy = weapon_busy()
	windows[.Hold].busy = hold_busy()
	windows[.Send].busy = send_busy()
	windows[.Ragdoll].busy = ragdoll_busy()
	windows[.Sway].busy = sway_busy()
	windows[.Lod].busy = lod_busy()
	windows[.Gibs].busy = gibs_busy()
	windows[.Motion].busy = motion_busy()
	windows[.Converter].busy = converter_busy()
	windows[.Material].busy = material_busy()
	windows[.Unity].busy = unity_busy()
	windows[.Unreal].busy = unreal_busy()
	windows[.Godot].busy = godot_busy()
	windows[.Asset_Check].busy = asset_check_busy()
	windows[.Shader].busy = shader_busy()
	windows[.Face].busy = face_busy()
	windows[.Publish].busy = publish_busy()
	if shot.path != "" {
		// A picture waits for the list and its pictures.
		windows[.Main].busy ||= jobs_busy(app.project.index.looking)
		windows[shot.window].busy ||= model_thumbs_busy(shot.window)
	}
	for &w in windows {
		if w.busy && (w.kind == .Main || window_shown(&w)) {
			return true
		}
	}
	return closing || retiring
}

app_poll :: proc() {
	dialog_collect()
	install_poll()
	doctor_poll()
	projects_poll()
	project_poll()
	new_project_poll()
	update_poll()
	hook_poll()
	setup_poll()
	toolgun_update_poll()
	if presenters.MOTIONBRICKS {
		motion_look()
	}
}

app_frame :: proc() {
	// With the update or setup window open, the screen under it takes no input.
	ui.inert = app.update.open || app.setup.open || app.self_update.open
	shortcuts()
	if ui.dropped != "" {
		// A restart is coming: nothing opens under the download.
		if app.self_update.download == nil {
			project_open(ui.dropped)
		}
		ui.dropped = ""
	}

	t := ui.theme
	path := ""
	if app.screen == .Project {
		path = app.project.path
	} else if app.screen == .Projects {
		path = app.projects.folder
	} else if engine, ok := app.engine.?; ok && app.screen == .Install {
		path = engine.path
	}
	if workbar(path) {
		if app.screen != .Home {
			if button("open-project-top", "Open project…") {
				dialog_open_file(.Open_Project)
			}
			if app.screen != .New_Project && button("new-project-top", "New project", app.screen == .Projects ? .Primary : .Normal, app.engine != nil) {
				go(.New_Project)
			}
		}
	}
	if clay.UI(clay.ID("root"))({layout = {sizing = {grow(), grow()}}, backgroundColor = t.background}) {
		if app.screen == .Home {
			home_screen()
		} else {
			if workspace_width() >= 840 {
				work_tree_toggle()
				if !ui.hide_tree {
					sidebar()
				}
			}
			if clay.UI(clay.ID("content"))({
				layout = {sizing = {grow(), grow()}, padding = pad(SPACE_4, SPACE_4), childGap = pxu(SPACE_3), layoutDirection = .TopToBottom},
				clip = {vertical = true, childOffset = clay.GetScrollOffset()},
			}) {
				switch app.screen {
				case .Home:
				case .Projects:
					projects_screen()
				case .Project:
					project_screen()
				case .Doctor:
					doctor_screen()
				case .Install:
					install_screen()
				case .New_Project:
					new_project_screen()
				case .Tools:
					tools_screen()
				case .Settings:
					settings_screen()
				}
			}
		}
		ui.inert = false
		update_modal()
		setup_modal()
		toolgun_update_modal()
	}
}

go :: proc(screen: Screen) {
	if app.screen == screen {
		return
	}
	// Project and New project go back to where they were opened from.
	if (screen == .Project || screen == .New_Project) && app.screen != .Project && app.screen != .New_Project {
		app.back = app.screen
	}
	app.screen = screen
	ui.again = true
	switch screen {
	case .Doctor:
		doctor_enter()
	case .New_Project:
		new_project_enter()
	case .Home, .Projects, .Project, .Install, .Tools, .Settings:
	}
}

// The back link of Project and New project.
back_link :: proc(id: string) -> bool {
	return link(id, app.back == .Home ? "< Home" : fmt_tprint("< ", screen_name(app.back)))
}

screen_name :: proc(screen: Screen) -> string {
	switch screen {
	case .Home:
		return "Home"
	case .Projects, .Project:
		return "Projects"
	case .Doctor:
		return "Doctor"
	case .Install:
		return "Install"
	case .New_Project:
		return "New project"
	case .Tools:
		return "Tools"
	case .Settings:
		return "Settings"
	}
	return ""
}

// The fixed shortcut table (rule KM6): Ctrl+O opens a project, Ctrl+N makes one,
// F5 looks again on the current screen.
@(private = "file")
shortcuts :: proc() {
	if key_pressed(sdl.K_O, CTRL) {
		dialog_open_file(.Open_Project)
	}
	if key_pressed(sdl.K_N, CTRL) {
		go(.New_Project)
	}
	if key_pressed(sdl.K_F5) {
		switch app.screen {
		case .Projects:
			projects_refresh()
		case .Project:
			project_load(app.project.path)
		case .Doctor:
			doctor_run()
		case .Install:
			install_look_again()
		case .Home, .New_Project, .Tools, .Settings:
		}
	}
}

// The sidebar: the install in use on every screen, and the screens (rules LN1,
// LN2).
@(private = "file")
sidebar :: proc() {
	t := ui.theme
	if clay.UI(clay.ID("sidebar"))({
		layout = {sizing = {fixed(SIDEBAR_WIDTH), grow()}, padding = pad(SPACE_2, SPACE_3), childGap = pxu(SPACE_1), layoutDirection = .TopToBottom},
		backgroundColor = t.surface,
		border = {color = t.border, width = {right = 1}},
	}) {
		if clay.UI()({layout = {sizing = {grow(), fit()}, padding = {pxu(SPACE_2), 0, 0, pxu(SPACE_3)}, layoutDirection = .TopToBottom}}) {
			section_label("Workspace")
			if engine, ok := app.engine.?; ok {
				label(fmt_tprint("s&box ", presenters.version_text(engine)), t.text_muted, SIZE_SMALL, .Mono)
				label(domain.engine_source_name(engine.source), t.text_muted, SIZE_SMALL)
			} else if job_done(app.install.lookup) || app.install.lookup == nil {
				label("No s&box install", t.text_muted, SIZE_SMALL)
			} else {
				label("Looking for s&box…", t.text_muted, SIZE_SMALL)
			}
		}
		nav("Projects", .Projects, app.screen == .Projects || app.screen == .Project || app.screen == .New_Project)
		nav("Doctor", .Doctor, app.screen == .Doctor)
		nav("Install", .Install, app.screen == .Install)
		nav("Settings", .Settings, app.screen == .Settings)
		nav("Tools", .Tools, app.screen == .Tools)
		if clay.UI(clay.ID("pinned-tools"))({
			layout = {sizing = {grow(), grow()}, layoutDirection = .TopToBottom},
			clip = {vertical = true, childOffset = clay.GetScrollOffset()},
			border = {color = t.border, width = {top = 1}},
		}) {
			tools_sidebar()
		}
	}
}

@(private = "file")
nav :: proc(text: string, screen: Screen, current: bool) {
	id := clay.ID("nav", u32(screen))
	focused := focusable(id)
	if clicked(id) || focused && (key_pressed(sdl.K_RETURN) || key_pressed(sdl.K_SPACE)) {
		focus_on(id)
		go(screen)
	}
	decl := list_row(id, current)
	decl.cornerRadius = clay.CornerRadiusAll(px(CORNER))
	decl.border = action_focus(focused)
	if clay.UI(id)(decl) {
		label(text, ui.theme.text, font = current ? .Semibold : .Regular, wrap = .None)
	}
}

fmt_tprint :: proc(parts: ..string) -> string {
	return strings.concatenate(parts, context.temp_allocator)
}

// An install kept in the window's own memory.
keep_engine :: proc(engine: domain.Engine) -> domain.Engine {
	context.allocator = ui.ctx.allocator
	kept := engine
	kept.path = strings.clone(engine.path)
	kept.executable = strings.clone(engine.executable)
	kept.version = strings.clone(engine.version)
	return kept
}

// Native folder and file pickers. They answer on another thread; the answer
// waits here until the next frame takes it.
Dialog :: enum {
	None,
	Projects_Folder,
	Open_Project,
	Install_Folder,
	New_Project_Folder,
	Retarget_Source,
	Retarget_Target,
	Retarget_Output,
	Retarget_Output_Folder,
	Retarget_Graph_Preset,
	// A file or folder added to the retargeter's batch.
	Retarget_Batch,
	// A source or target of the retargeter's two-character mode.
	Retarget_Duo_File,
	// A Toyxyz Blender Retargeter bone mapping file read onto both rigs, or
	// written from them.
	Retarget_Toyxyz_Import,
	Retarget_Toyxyz_Export,
	// The rigger's character file, and the folder it saves to.
	Rigger_File,
	Rigger_Folder,
	Rigger_Gmod_Source,
	Rigger_Gmod_Output,
	Rigger_Gmod_Folder,
	// Smart Port's source model, its graph and the target character.
	Smartport_Source,
	Smartport_Target,
	Smartport_Graph,
	Smartport_Folder,
	Mocap_Input,
	Mocap_Target,
	Mocap_Folder,
	Mocap_Models,
	Actionmesh_Input,
	Actionmesh_Asset,
	Actionmesh_Output,
	Actionmesh_Models,
	Actionmesh_Repo,
	Actionmesh_Python,
	Actionmesh_Blender,
	// The Arm Retargeter: source files (several at once), a custom target
	// model or FBX of hands, a model to add to, the project, a weapon model.
	Arm_Sources,
	Arm_Target_Model,
	Arm_Target_Hands,
	Arm_Output,
	Arm_Project,
	Arm_Weapon,
	// Animation check: the model whose clips are checked, and more clips for it.
	Anim_Check_Model,
	Anim_Check_Clips,
	Anim_Check_Film,
	// The Weapon Importer's weapon file and project.
	Weapon_File,
	Hold_Project,
	Hold_Animation,
	Hold_Model,
	Hold_Save,
	Send_Project,
	Send_Animation,
	Weapon_Project,
	Weapon_Picture,
	Weapon_Clips,
	Weapon_Attachment,
	Weapon_Attach_Sound,
	Weapon_Attach_Lens,
	Weapon_Attach_Image,
	Weapon_Attach_Ramp,
	Weapon_Sound,
	Weapon_Effect,
	Weapon_Skin_Image,
	Weapon_Skin_Folder,
	// Ragdoll and hitboxes: the model, and a new model to write.
	Ragdoll_Model,
	Ragdoll_Output,
	// Sway: the model, and a new model to make of a mesh file.
	Sway_Model,
	Sway_Output,
	// LODs and collision: the model, and a new model to write.
	Lod_Model,
	Lod_Output,
	// Gibs: the model, and a new model to write.
	Gibs_Model,
	Gibs_Output,
	Gibs_Inside,
	Gibs_Texture,
	// The file converter: the file, an MMD motion's model, and the new file.
	Converter_File,
	Converter_Model,
	Converter_Output,
	// The MotionBricks editor: a pose's clip.
	Motion_Clip,
	// Another character for the motion editor's figures.
	Motion_Model,
	// The object's own model there, in place of a block.
	Motion_Prop,
	// The Material converter: sources (files or a folder), where to write.
	Material_Sources,
	Material_Folder,
	Material_Output,
	// The Unity importer: a package, a project or game folder, the project to write into.
	Unity_Package,
	Unity_Folder,
	Unity_Output,
	// The Unreal importer: a project file, .pak or .utoc; a project or game
	// folder; the project to write into; a game's mappings (.usmap); a
	// project's engine folder.
	Unreal_File,
	Unreal_Folder,
	Unreal_Output,
	Unreal_Mappings,
	Unreal_Engine,
	// The Godot importer: a project.godot, .pck or game executable; a
	// project or game folder; the project to write into.
	Godot_File,
	Godot_Folder,
	Godot_Output,
	// Asset check: the project, model and its JSON contract.
	Asset_Check_Project,
	Asset_Check_Model,
	Asset_Check_Contract,
	// Shader quality: the shader, and the project its C# goes into.
	Shader_File,
	Shader_Project,
	// Face shapes: the head with shapes, the head to give them to, the new
	// model to write.
	Face_Source,
	Face_Target,
	Face_Output,
	// Publish: the model, and a picture of it.
	Publish_Model,
	Publish_Picture,
}

@(private = "file")
dialog_lock: sync.Mutex
@(private = "file")
dialog_answers: [dynamic]^Dialog_Request

// The native callback can arrive after the requesting window was closed
// and another instance of that same tool opened.
@(private = "file")
Dialog_Request :: struct {
	purpose: Dialog,
	owner:   Window,
	id:      sdl.WindowID,
	paths:   []string,
}

@(private = "file")
dialog_request :: proc(purpose: Dialog) -> ^Dialog_Request {
	request := new(Dialog_Request, runtime.heap_allocator())
	request^ = {purpose = purpose, owner = ui.kind, id = ui.id}
	return request
}

// How long a picker may take to show. A window asks for no second one before.
@(private = "file")
DIALOG_WAIT_MS :: 5000

// Whether a window may open a picker: a double-click, or another click while
// the desktop is slow to show the first one, opens no second.
@(private = "file")
dialog_free :: proc() -> bool {
	now := sdl.GetTicks()
	if ui.picking != 0 && now - ui.picking < DIALOG_WAIT_MS {
		return false
	}
	ui.picking = max(now, 1)
	return true
}

dialog_open_folder :: proc(purpose: Dialog, start := "") {
	if dialog_free() {
		sdl.ShowOpenFolderDialog(dialog_done, dialog_request(purpose), ui.window, dialog_location(purpose, start), false)
	}
}

// The folder a picker starts in. With a project open that is the current
// path's, or the nearest above it that exists, else the project's Assets.
@(private = "file")
dialog_location :: proc(purpose: Dialog, start: string) -> cstring {
	project := project_directory()
	if project == "" {
		return start != "" ? strings.clone_to_cstring(start, context.temp_allocator) : nil
	}
	at, in_assets := start, true
	if start == "" {
		at, in_assets = dialog_current(purpose)
	}
	assets := strings.concatenate({project, "/Assets"}, context.temp_allocator)
	switch {
	case at == "" && !in_assets:
		return nil
	case at == "":
		at = assets
	case !filepath.is_abs(at):
		at = strings.concatenate({assets, "/", at}, context.temp_allocator)
	}
	for app.services.files.kind(at) != .Directory {
		parent := filepath.dir(at)
		if parent == at || parent == "." {
			return nil
		}
		at = parent
	}
	// The slash says it is the folder to be in, not one to choose.
	return strings.clone_to_cstring(strings.concatenate({strings.trim_right(at, "/\\"), "/"}, context.temp_allocator), context.temp_allocator)
}

// The path a picker would replace, and whether it falls back on the project's
// Assets: a picker for a model or an output does.
@(private = "file")
dialog_current :: proc(purpose: Dialog) -> (path: string, in_assets: bool) {
	text :: proc(f: ^Field) -> string {
		return strings.trim_space(field_text(f))
	}
	in_assets = true
	#partial switch purpose {
	case .Retarget_Source, .Retarget_Batch:
		path = app.retarget.rigs[.Source].path
	case .Retarget_Target:
		// The install's own armature is not where the user's models are.
		path = app.retarget.target_index < 0 ? app.retarget.rigs[.Target].path : ""
	case .Retarget_Output:
		path = app.retarget.output_path
	case .Retarget_Output_Folder:
		path = text(&app.retarget.output_folder)
	case .Retarget_Duo_File:
		path = app.retarget.duo.asking != nil ? text(app.retarget.duo.asking) : ""
	case .Smartport_Source:
		path = text(&smart_port.fields[.Source])
	case .Smartport_Graph:
		path = text(&smart_port.fields[.Graph])
	case .Smartport_Target:
		path = text(&smart_port.fields[.Target])
	case .Smartport_Folder:
		path = text(&smart_port.fields[.Folder])
	case .Actionmesh_Asset:
		path = text(&actionmesh_panel.asset)
	case .Rigger_File:
		path = app.rigger.path
	case .Arm_Target_Model:
		path = app.arm.custom[.Custom_Model]
	case .Arm_Target_Hands:
		path = app.arm.custom[.Custom_Hands]
	case .Arm_Output:
		path = app.arm.existing
	case .Anim_Check_Model, .Anim_Check_Clips, .Anim_Check_Film:
		path = app.anim_check.path
	case .Weapon_File:
		path = app.weapon.path
	case .Ragdoll_Model:
		path = app.ragdoll.path
	case .Ragdoll_Output:
		path = text(&app.ragdoll.output)
	case .Sway_Model:
		path = app.sway.path
	case .Sway_Output:
		path = text(&app.sway.output)
	case .Lod_Model:
		path = app.lod.path
	case .Lod_Output:
		path = text(&app.lod.output)
	case .Gibs_Model:
		path = app.gibs.path
	case .Gibs_Output:
		path = text(&app.gibs.output)
	case .Gibs_Inside, .Gibs_Texture:
		path = gibs_texture_path(purpose)
	case .Converter_File:
		path = app.converter.path
	case .Converter_Model:
		path = app.converter.model != "" ? app.converter.model : app.converter.path
	case .Converter_Output:
		path = text(&app.converter.output)
	case .Unity_Output:
		path = text(&app.unity.output)
	case .Unreal_Output:
		path = text(&app.unreal.output)
	case .Godot_Output:
		path = text(&app.godot.output)
	case .Asset_Check_Project:
		path = text(&app.asset_check.project)
	case .Asset_Check_Model:
		path = text(&app.asset_check.model)
	case .Asset_Check_Contract:
		path = text(&app.asset_check.contract)
	case .Shader_File:
		path = text(&app.shader.path)
	case .Face_Source:
		path = app.face.paths[FACE_SOURCE]
	case .Face_Target:
		path = app.face.paths[FACE_TARGET]
	case .Face_Output:
		path = text(&app.face.output)
	case .Publish_Model:
		path = app.publish.path
	case .Arm_Sources, .Arm_Weapon, .Mocap_Target, .Weapon_Attachment, .Weapon_Attach_Lens, .Motion_Clip, .Motion_Model, .Motion_Prop, .Material_Output, .Rigger_Gmod_Folder, .Hold_Animation, .Hold_Model, .Send_Animation:
	case .Mocap_Input:
		return text(&mocap_panel.input), false
	case .Rigger_Gmod_Source, .Rigger_Gmod_Output:
		return app.rigger.gmod_source, false
	case:
		return "", false
	}
	return
}

dialog_open_file :: proc(purpose: Dialog, many := false) {
	if !dialog_free() {
		return
	}
	@(static) project := [1]sdl.DialogFileFilter{{name = "s&box project", pattern = "sbproj"}}
	@(static) json := [1]sdl.DialogFileFilter{{name = "JSON", pattern = "json"}}
	// The formats the retargeter reads, sources and custom targets alike.
	@(static) animation := [2]sdl.DialogFileFilter {
		{name = "Rigs and animations (FBX, glTF/GLB/VRM, BVH, VMDL/.skel, DMX, MDL, MMD PMX/PMD/VMD/VPD, RenderWare DFF/ANM/AN5, EA ANT CBA)", pattern = "fbx;glb;gltf;vrm;bvh;vmdl;skel;mdl;dmx;pmx;pmd;vmd;vpd;dff;anm;an5;cba"},
		{name = "All files", pattern = "*"},
	}
	@(static) sendable := [2]sdl.DialogFileFilter {
		{name = "Animations (FBX, glTF/GLB/VRM, BVH, VMDL, DMX, MDL, MMD, RenderWare, EA ANT) and captures (HMOTION)", pattern = "fbx;glb;gltf;vrm;bvh;hmotion;vmdl;skel;mdl;dmx;pmx;pmd;vmd;vpd;dff;anm;an5;cba"},
		{name = "All files", pattern = "*"},
	}
	@(static) model := [1]sdl.DialogFileFilter{{name = "s&box model", pattern = "vmdl"}}
	@(static) recording := [1]sdl.DialogFileFilter{{name = "Motion capture (MP4, MOV, HMOTION)", pattern = "mp4;mov;hmotion"}}
	@(static) actionmesh_input := [2]sdl.DialogFileFilter{{name = "Video or animated GLB (MP4, MOV, MKV, WEBM, AVI, GIF, GLB)", pattern = "mp4;mov;mkv;avi;webm;gif;m4v;glb"}, {name = "All files", pattern = "*"}}
	@(static) actionmesh_asset := [2]sdl.DialogFileFilter{{name = "Mesh (GLB, OBJ)", pattern = "glb;obj"}, {name = "All files", pattern = "*"}}
	@(static) executable := [1]sdl.DialogFileFilter{{name = "All files", pattern = "*"}}
	@(static) gmod := [1]sdl.DialogFileFilter{{name = "Garry's Mod addon or model", pattern = "gma;mdl"}}
	@(static) character := [2]sdl.DialogFileFilter {
		{name = "Characters and addons (FBX, OBJ, glTF, GLB, MDL, GMA)", pattern = "fbx;obj;gltf;glb;mdl;gma"},
		{name = "All files", pattern = "*"},
	}
	@(static) any_model := [2]sdl.DialogFileFilter{{name = "s&box model, editable or compiled", pattern = "vmdl;vmdl_c"}, {name = "All files", pattern = "*"}}
	@(static) graph := [2]sdl.DialogFileFilter{{name = "Animation graph (AnimGraph2 .ag, AnimGraph1 .vanmgrph)", pattern = "ag;vanmgrph"}, {name = "All files", pattern = "*"}}
	@(static) arm_sources := [2]sdl.DialogFileFilter{{name = "First-person animation (FBX) or weapon model (VMDL)", pattern = "fbx;vmdl;vmdl_c"}, {name = "All files", pattern = "*"}}
	@(static) fbx := [1]sdl.DialogFileFilter{{name = "FBX", pattern = "fbx"}}
	@(static) weapon := [1]sdl.DialogFileFilter{{name = "Weapon model (VMDL or FBX)", pattern = "vmdl;vmdl_c;fbx"}}
	@(static) weapon_file := [2]sdl.DialogFileFilter{{name = "Weapon (FBX, GLB or glTF)", pattern = "fbx;glb;gltf"}, {name = "All files", pattern = "*"}}
	@(static) rigged := [2]sdl.DialogFileFilter{{name = "Rigged models (VMDL, FBX, glTF, GLB, DMX)", pattern = "vmdl;fbx;gltf;glb;vrm;dmx"}, {name = "All files", pattern = "*"}}
	@(static) materials := [2]sdl.DialogFileFilter{{name = "Models, materials and textures (glTF, GLB, FBX, OBJ, Unity .mat, Unreal JSON, images)", pattern = "gltf;glb;fbx;obj;mtl;mat;json;png;jpg;jpeg;tga;psd;tif;tiff;dds;bmp;webp"}, {name = "All files", pattern = "*"}}
	// One for all three: the engine is found by what is picked.
	@(static) import_sources := [2]sdl.DialogFileFilter{{name = "Unity package, Unreal or Godot project or game (.unitypackage, .001, .uproject, .pak, .utoc, project.godot, .pck, executable)", pattern = "unitypackage;001;uproject;pak;utoc;godot;pck;exe;x86_64;arm64"}, {name = "All files", pattern = "*"}}
	@(static) usmap := [2]sdl.DialogFileFilter{{name = "Unreal mappings (.usmap)", pattern = "usmap"}, {name = "All files", pattern = "*"}}
	@(static) shaders := [2]sdl.DialogFileFilter{{name = "Slang, VFX and Shader Graph", pattern = "shader;slang;slangh;hlsl;fxc;shdrgrph;shdrfunc"}, {name = "All files", pattern = "*"}}
	@(static) weapon_part := [1]sdl.DialogFileFilter{{name = "Model (FBX, GLB, glTF or VMDL)", pattern = "fbx;glb;gltf;vmdl"}}
	@(static) sound := [1]sdl.DialogFileFilter{{name = "Sound (WAV, MP3, OGG or FLAC)", pattern = "wav;mp3;ogg;flac"}}
	@(static) prefab := [1]sdl.DialogFileFilter{{name = "s&box prefab", pattern = "prefab"}}
	@(static) picture := [1]sdl.DialogFileFilter{{name = "Picture (PNG or JPEG)", pattern = "png;jpg;jpeg"}}
	filters: []sdl.DialogFileFilter
	#partial switch purpose {
	case .Arm_Sources:
		filters = arm_sources[:]
	case .Arm_Target_Model:
		filters = any_model[:]
	case .Arm_Target_Hands:
		filters = fbx[:]
	case .Arm_Output:
		filters = model[:]
	case .Arm_Weapon:
		filters = weapon[:]
	case .Weapon_File:
		filters = weapon_file[:]
	case .Weapon_Attachment, .Weapon_Attach_Lens:
		filters = weapon_part[:]
	case .Ragdoll_Model, .Sway_Model:
		filters = rigged[:]
	case .Anim_Check_Model:
		filters = anim_models[:]
	case .Anim_Check_Clips:
		filters = anim_clips[:]
	case .Hold_Animation:
		filters = animation[:]
	case .Send_Animation:
		filters = sendable[:]
	case .Hold_Model:
		filters = lod_models[:]
	case .Lod_Model, .Gibs_Model:
		filters = lod_models[:]
	case .Gibs_Inside:
		@(static) insides := [1]sdl.DialogFileFilter{{name = "Picture or s&box material", pattern = "png;jpg;jpeg;tga;webp;psd;tif;tiff;bmp;vmat"}}
		filters = insides[:]
	case .Converter_File:
		filters = converter_files[:]
	case .Converter_Model:
		filters = converter_models[:]
	case .Motion_Clip:
		filters = motion_clips[:]
	case .Motion_Model, .Motion_Prop:
		filters = any_model[:]
	case .Material_Sources:
		filters = materials[:]
	case .Unity_Package, .Unreal_File, .Godot_File:
		filters = import_sources[:]
	case .Unreal_Mappings:
		filters = usmap[:]
	case .Shader_File:
		filters = shaders[:]
	case .Face_Source, .Face_Target:
		filters = face_heads[:]
	case .Publish_Model:
		filters = model[:]
	case .Weapon_Attach_Sound, .Weapon_Sound:
		filters = sound[:]
	case .Weapon_Effect:
		filters = prefab[:]
	case .Publish_Picture, .Weapon_Picture, .Weapon_Attach_Image, .Weapon_Attach_Ramp, .Weapon_Skin_Image:
		filters = picture[:]
	case .Weapon_Clips, .Retarget_Source, .Retarget_Target, .Retarget_Batch, .Smartport_Target:
		filters = animation[:]
	case .Retarget_Output, .Mocap_Target, .Asset_Check_Model:
		filters = model[:]
	case .Retarget_Graph_Preset, .Asset_Check_Contract:
		filters = json[:]
	case .Smartport_Source:
		filters = any_model[:]
	case .Smartport_Graph:
		filters = graph[:]
	case .Mocap_Input:
		filters = recording[:]
	case .Actionmesh_Input:
		filters = actionmesh_input[:]
	case .Actionmesh_Asset:
		filters = actionmesh_asset[:]
	case .Actionmesh_Python, .Actionmesh_Blender:
		filters = executable[:]
	case .Retarget_Toyxyz_Import:
		filters = toyxyz_mapping_filter[:]
	case .Rigger_File:
		filters = character[:]
	case .Rigger_Gmod_Source:
		filters = gmod[:]
	case:
		filters = project[:]
	}
	sdl.ShowOpenFileDialog(dialog_done, dialog_request(purpose), ui.window, raw_data(filters), i32(len(filters)), dialog_location(purpose, ""), many)
}

// The Toyxyz Blender Retargeter's bone mapping files.
@(private = "file")
toyxyz_mapping_filter := [1]sdl.DialogFileFilter{{name = "Toyxyz Blender Retargeter bone mapping", pattern = "json"}}

@(private = "file")
vmdl_filter := [1]sdl.DialogFileFilter{{name = "s&box model", pattern = "vmdl"}}

// Asks where to write a new file.
dialog_save_file :: proc(purpose: Dialog) {
	if !dialog_free() {
		return
	}
	filters: []sdl.DialogFileFilter
	#partial switch purpose {
	case .Retarget_Toyxyz_Export:
		filters = toyxyz_mapping_filter[:]
	case .Ragdoll_Output, .Sway_Output:
		filters = vmdl_filter[:]
	case .Lod_Output, .Gibs_Output, .Face_Output:
		filters = vmdl_filter[:]
	case .Converter_Output:
		filters = converter_outputs[app.converter.format][:]
	case .Gibs_Texture:
		@(static) picture := [1]sdl.DialogFileFilter{{name = "PNG picture", pattern = "png"}}
		filters = picture[:]
	case .Rigger_Gmod_Output:
		@(static) override := [1]sdl.DialogFileFilter{{name = "Garry's Mod override", pattern = "gma"}}
		filters = override[:]
	}
	sdl.ShowSaveFileDialog(dialog_done, dialog_request(purpose), ui.window, raw_data(filters), i32(len(filters)), dialog_location(purpose, ""))
}

@(private = "file")
dialog_done :: proc "c" (user_data: rawptr, files: [^]cstring, filter: i32) {
	context = runtime.default_context()
	context.allocator = runtime.heap_allocator()
	request := (^Dialog_Request)(user_data)
	// Cancelled without a name. Zenity's comes as one empty name.
	count := 0
	for files != nil && files[count] != nil && files[count] != "" {
		count += 1
	}
	request.paths = make([]string, count)
	for i in 0 ..< count {
		request.paths[i] = strings.clone(string(files[i]))
	}
	sync.mutex_lock(&dialog_lock)
	append(&dialog_answers, request)
	sync.mutex_unlock(&dialog_lock)
	wake()
}

@(private = "file")
dialog_collect :: proc() {
	sync.mutex_lock(&dialog_lock)
	answers := dialog_answers
	dialog_answers = nil
	sync.mutex_unlock(&dialog_lock)
	for answer in answers {
		w := &windows[answer.owner]
		if w.id == answer.id {
			w.picking = 0
			if len(answer.paths) > 0 {
				dialog_deliver(w, answer)
			}
		}
		for p in answer.paths {
			delete(p, runtime.heap_allocator())
		}
		delete(answer.paths, runtime.heap_allocator())
		free(answer, runtime.heap_allocator())
	}
	delete(answers)
}

@(private = "file")
dialog_deliver :: proc(w: ^Ui, answer: ^Dialog_Request) {
	previous := ui
	ui = w
	defer ui = previous
	context = w.ctx
	path := answer.paths[0]
	switch answer.purpose {
	case .None:
	case .Projects_Folder:
		projects_list(path)
	case .Open_Project:
		project_open(path)
	case .Install_Folder:
		install_use_folder(path)
	case .New_Project_Folder:
		field_set(&app.new.folder, path)
		new_project_replan()
	case .Retarget_Source, .Retarget_Target, .Retarget_Output, .Retarget_Output_Folder, .Retarget_Batch:
		retarget_dialog_answer(answer.purpose, path)
	case .Retarget_Duo_File, .Retarget_Graph_Preset:
		retarget_dialog_answer(answer.purpose, path)
	case .Retarget_Toyxyz_Import, .Retarget_Toyxyz_Export:
		toyxyz_dialog_answer(answer.purpose, path)
	case .Rigger_File, .Rigger_Folder, .Rigger_Gmod_Source, .Rigger_Gmod_Output, .Rigger_Gmod_Folder:
		rigger_dialog_answer(answer.purpose, path)
	case .Smartport_Source, .Smartport_Target, .Smartport_Graph, .Smartport_Folder:
		smartport_dialog_answer(answer.purpose, path)
	case .Mocap_Input, .Mocap_Target, .Mocap_Folder, .Mocap_Models:
		mocap_dialog_answer(answer.purpose, path)
	case .Actionmesh_Input, .Actionmesh_Asset, .Actionmesh_Output, .Actionmesh_Models, .Actionmesh_Repo, .Actionmesh_Python, .Actionmesh_Blender:
		actionmesh_dialog_answer(answer.purpose, path)
	case .Arm_Sources, .Arm_Target_Model, .Arm_Target_Hands, .Arm_Output, .Arm_Project, .Arm_Weapon:
		arm_dialog_answer(answer.purpose, answer.paths)
	case .Anim_Check_Model:
		anim_check_open_file(path)
	case .Anim_Check_Clips:
		anim_check_add_clips(answer.paths)
	case .Anim_Check_Film:
		anim_film_start(path)
	case .Weapon_File, .Weapon_Project, .Weapon_Picture, .Weapon_Clips, .Weapon_Attachment, .Weapon_Attach_Sound, .Weapon_Attach_Lens, .Weapon_Attach_Image, .Weapon_Attach_Ramp, .Weapon_Sound, .Weapon_Effect, .Weapon_Skin_Image, .Weapon_Skin_Folder:
		weapon_dialog_answer(answer.purpose, answer.paths)
	case .Hold_Project, .Hold_Animation, .Hold_Model, .Hold_Save:
		hold_dialog_answer(answer.purpose, path)
	case .Send_Project:
		send_project_set(path)
	case .Send_Animation:
		send_open_file(path)
	case .Ragdoll_Model, .Ragdoll_Output:
		ragdoll_dialog_answer(answer.purpose, path)
	case .Sway_Model, .Sway_Output:
		sway_dialog_answer(answer.purpose, path)
	case .Lod_Model, .Lod_Output:
		lod_dialog_answer(answer.purpose, path)
	case .Gibs_Model, .Gibs_Output, .Gibs_Inside, .Gibs_Texture:
		gibs_dialog_answer(answer.purpose, path)
	case .Converter_File, .Converter_Model, .Converter_Output:
		converter_dialog_answer(answer.purpose, path)
	case .Motion_Clip:
		motion_dialog_answer(answer.purpose, path)
	case .Motion_Model:
		motion_model_use(path)
	case .Motion_Prop:
		motion_prop_use(path)
	case .Material_Sources, .Material_Folder, .Material_Output:
		material_dialog_answer(answer.purpose, answer.paths)
	case .Unity_Package, .Unity_Folder, .Unreal_File, .Unreal_Folder, .Godot_File, .Godot_Folder:
		// As if it was dropped: the part for its engine opens it.
		tool_drops_give(w, answer.paths[:1])
	case .Unity_Output:
		unity_dialog_answer(answer.purpose, answer.paths)
	case .Unreal_Output, .Unreal_Mappings, .Unreal_Engine:
		unreal_dialog_answer(answer.purpose, answer.paths)
	case .Godot_Output:
		godot_dialog_answer(answer.purpose, answer.paths)
	case .Asset_Check_Project, .Asset_Check_Model, .Asset_Check_Contract:
		asset_check_dialog_answer(answer.purpose, path)
	case .Shader_File, .Shader_Project:
		shader_dialog_answer(answer.purpose, answer.paths)
	case .Face_Source, .Face_Target, .Face_Output:
		face_dialog_answer(answer.purpose, path)
	case .Publish_Model, .Publish_Picture:
		publish_dialog_answer(answer.purpose, path)
	}
	w.dirty = true
}

// The window's settings file, beside the CLI's settings.json.
@(private = "file")
GUI_SETTINGS :: "gui.json"

@(private = "file")
gui_settings_path :: proc() -> string {
	folder := app.services.env.config_directory(context.temp_allocator)
	if folder == "" {
		return ""
	}
	return fmt_tprint(folder, "/", GUI_SETTINGS)
}

@(private = "file")
gui_settings_load :: proc() {
	path := gui_settings_path()
	if path == "" {
		return
	}
	data, ok := app.services.files.read_file(path, ui.ctx.allocator)
	if !ok {
		return
	}
	value, _, _ := jsondoc.parse(string(data), ui.ctx.allocator)
	app.gui, _ = value.(jsondoc.Object)
	if presenters.tools_carry_over(&app.gui, ui.ctx.allocator) {
		gui_settings_save()
	}
}

gui_setting :: proc(key: string) -> string {
	value, _ := jsondoc.get(app.gui, key)
	s, _ := value.(string)
	return s
}

gui_set :: proc(key, value: string) {
	context.allocator = windows[.Main].ctx.allocator
	jsondoc.set(&app.gui, strings.clone(key), strings.clone(value))
	gui_settings_save()
}

// Writes the GUI settings as they are in app.gui.
gui_settings_save :: proc() {
	path := gui_settings_path()
	if path == "" {
		return
	}
	folder := app.services.env.config_directory(context.temp_allocator)
	if app.services.files.make_directory(folder) {
		_ = app.services.files.write_file(path, transmute([]byte)jsondoc.to_string(app.gui, context.temp_allocator))
	}
}
