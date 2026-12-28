package presenters

import "../jsondoc"

// The tools toolgun offers besides its screens. Users turn on the ones they
// use; a tool that is on shows where it is useful, such as the sidebar.
Tool :: enum {
	Motion,
	Rigger,
	Face_Shapes,
	Ragdoll,
	Sway,
	Retargeter,
	Arm_Retargeter,
	Weapon_Importer,
	Hold_Item,
	Send_Movie,
	Lod,
	Breakable,
	Converter,
	Material,
	Unity_Importer,
	Unreal_Importer,
	Godot_Importer,
	Asset_Check,
	Shader_Quality,
	Publish,
}

// What a tool works on, in the order the tools are listed.
Tool_Category :: enum {
	Motion,
	Characters,
	Animation,
	Weapons,
	Movie_Maker,
	Models,
	Importers,
	Project,
}

Tool_Category_Info :: struct {
	name: string,
	// Its key in the GUI settings' "tools_collapsed" object.
	key:  string,
}

// Whether the MotionBricks editor can be opened. It is listed as disabled
// without.
MOTIONBRICKS :: false
MOTIONBRICKS_DISABLED :: "MotionBricks is disabled in this version."

TOOL_CATEGORIES := [Tool_Category]Tool_Category_Info {
	.Motion = {MOTIONBRICKS ? "MotionBricks" : "MotionBricks (disabled)", "motionbricks"},
	.Characters = {"Characters", "characters"},
	.Animation = {"Animation", "animation"},
	.Weapons = {"Weapons", "weapons"},
	.Movie_Maker = {"Movie Maker", "movie_maker"},
	.Models = {"Models and materials", "models"},
	.Importers = {"Importers", "importers"},
	.Project = {"Check and publish", "project"},
}

Tool_Info :: struct {
	name:     string,
	summary:  string,
	// Its key in the GUI settings' "tools" object.
	key:      string,
	category: Tool_Category,
}

TOOLS := [Tool]Tool_Info {
	.Motion = {
		name = MOTIONBRICKS ? "Motion editor" : "Motion editor (disabled)",
		summary = "Makes motions for objects in the open s&box scene, such as sitting on a chair or leaning on a wall, and hit reactions, and plays them on a character.",
		key = "motionbricks",
		category = .Motion,
	},
	.Retargeter = {
		name = "Retargeter",
		summary = "Moves animations from FBX, glTF, BVH or VMDL rigs onto an s&box armature, humans and animals alike.",
		key = "retargeter",
		category = .Animation,
	},
	.Rigger = {
		name = "Rigger",
		summary = "Rig an FBX, OBJ, glTF, GLB or Source MDL for s&box, or replace an existing rig.",
		key = "rigger",
		category = .Characters,
	},
	.Arm_Retargeter = {
		name = "Arm Retargeter",
		summary = "Retargets first-person hand and arm animations onto your FPS arms, weapons and their graphs included.",
		key = "arm_retargeter",
		category = .Animation,
	},
	.Weapon_Importer = {
		name = "Weapon Importer",
		summary = "Turns a weapon model (FBX, GLB or glTF) into an s&box weapon: model, action graph, first-person viewmodel and prefabs held by the Citizen or the Human.",
		key = "weapon_importer",
		category = .Weapons,
	},
	.Hold_Item = {
		name = "Hold item",
		summary = "Makes a character hold any item properly in a Movie Maker animation: one hand, both hands or in use.",
		key = "hold_item",
		category = .Movie_Maker,
	},
	.Send_Movie = {
		name = "Send to Movie Maker",
		summary = "Put a mocap or animation file onto a character in your movie.",
		key = "send_movie",
		category = .Movie_Maker,
	},
	.Ragdoll = {
		name = "Ragdoll and hitboxes",
		summary = "Fits physics bodies, joints with limits and hitboxes to any rigged character, so it can ragdoll and take damage.",
		key = "ragdoll",
		category = .Characters,
	},
	.Sway = {
		name = "Sway",
		summary = "Makes tails, hair, skirts and other loose parts move on their own: finds their bones and gives them physics bodies and soft joints.",
		key = "sway",
		category = .Characters,
	},
	.Lod = {
		name = "LODs and collision",
		summary = "Makes levels of detail and convex collision for any model, from a quick prop to a million-triangle scan.",
		key = "lod",
		category = .Models,
	},
	.Breakable = {
		name = "Breakable Props",
		summary = "Cuts any model into glass shards, wood splinters, stone chunks or metal plates that fall apart in s&box when it is shot or hit.",
		key = "breakable",
		category = .Models,
	},
	.Converter = {
		name = "File converter",
		summary = "Turns FBX, BVH, glTF, GLB and MikuMikuDance files into FBX, glTF, GLB or BVH, with skeleton, motion, mesh, weights and materials.",
		key = "converter",
		category = .Models,
	},
	.Material = {
		name = "Material converter",
		summary = "Turns glTF, FBX, OBJ, Unity and Unreal materials and loose texture sets into s&box materials, terrain and decals.",
		key = "material",
		category = .Models,
	},
	.Unity_Importer = {
		name = "Unity importer",
		summary = "Brings Unity packages, projects and built games into s&box: models, prefabs, scenes, materials and humanoid animations.",
		key = "unity_importer",
		category = .Importers,
	},
	.Unreal_Importer = {
		name = "Unreal importer",
		summary = "Brings Unreal projects and cooked games into s&box: meshes with LODs and collision, materials, animations, physics assets and levels with terrain.",
		key = "unreal_importer",
		category = .Importers,
	},
	.Godot_Importer = {
		name = "Godot importer",
		summary = "Brings Godot 3 and 4 projects and exported games into s&box: scenes, prefabs, models with clips, materials, lights and collision.",
		key = "godot_importer",
		category = .Importers,
	},
	.Asset_Check = {
		name = "Asset check",
		summary = "Finds missing, broken, stale, oversized, duplicate and unused assets in a project, and fixes them with an undo.",
		key = "asset_check",
		category = .Project,
	},
	.Shader_Quality = {
		name = "Shader quality",
		summary = "Finds what makes a shader expensive and gives it quality tiers that follow the video settings, measured in s&box.",
		key = "shader_quality",
		category = .Project,
	},
	.Face_Shapes = {
		name = "Face shapes",
		summary = "Copies a head's expressions, visemes and blend shapes onto another head, so s&box lipsync and morphs drive it.",
		key = "face_shapes",
		category = .Characters,
	},
	.Publish = {
		name = "Publish",
		summary = "Puts a model on sbox.game for everyone to use, without the editor open: log in with Steam, pick a team, press Publish.",
		key = "publish",
		category = .Project,
	},
}

@(private = "file")
TOOLS_SETTING :: "tools"

// The tools that are on in GUI settings. A tool never turned on or off is on,
// so a new tool is found where it is useful.
tools_enabled :: proc(settings: jsondoc.Object) -> (enabled: bit_set[Tool]) {
	value, _ := jsondoc.get(settings, TOOLS_SETTING)
	saved, _ := value.(jsondoc.Object)
	for info, tool in TOOLS {
		on, found := jsondoc.get(saved, info.key)
		if b, is_bool := on.(bool); !found || !is_bool || b {
			enabled += {tool}
		}
	}
	return
}

// Turns a tool on or off in GUI settings, keeping the others as they are.
tools_set_enabled :: proc(settings: ^jsondoc.Object, tool: Tool, on: bool, allocator := context.allocator) {
	context.allocator = allocator
	value, _ := jsondoc.get(settings^, TOOLS_SETTING)
	saved, _ := value.(jsondoc.Object)
	jsondoc.set(&saved, TOOLS[tool].key, on)
	jsondoc.set(settings, TOOLS_SETTING, saved)
}

@(private = "file")
COLLAPSED_SETTING :: "tools_collapsed"

// The categories collapsed in the sidebar, from GUI settings. One never
// collapsed or opened is open.
tools_collapsed :: proc(settings: jsondoc.Object) -> (collapsed: bit_set[Tool_Category]) {
	value, _ := jsondoc.get(settings, COLLAPSED_SETTING)
	saved, _ := value.(jsondoc.Object)
	for info, category in TOOL_CATEGORIES {
		on, _ := jsondoc.get(saved, info.key)
		if b, is_bool := on.(bool); is_bool && b {
			collapsed += {category}
		}
	}
	return
}

// Collapses or opens a category in GUI settings, keeping the others as they are.
tools_set_collapsed :: proc(settings: ^jsondoc.Object, category: Tool_Category, on: bool, allocator := context.allocator) {
	context.allocator = allocator
	value, _ := jsondoc.get(settings^, COLLAPSED_SETTING)
	saved, _ := value.(jsondoc.Object)
	jsondoc.set(&saved, TOOL_CATEGORIES[category].key, on)
	jsondoc.set(settings, COLLAPSED_SETTING, saved)
}
