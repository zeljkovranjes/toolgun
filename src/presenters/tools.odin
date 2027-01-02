package presenters

import "core:fmt"
import "core:strings"

import "../jsondoc"

// The tools toolgun offers besides its screens, in the order they are listed.
// Users turn on the ones they use; a tool that is on shows where it is useful,
// such as the sidebar.
Tool :: enum {
	Import,
	Convert,
	Weapon,
	Rigger,
	Face_Shapes,
	Physics,
	Retargeter,
	Anim_Check,
	Movie_Maker,
	Lod,
	Gibs,
	Project_Check,
	Publish,
	Motion,
}

// What a tool's window can show. Most tools have one part; the others choose
// between theirs at the top of the window, and each keeps its own work.
Tool_Part :: enum {
	Unity_Importer,
	Unreal_Importer,
	Godot_Importer,
	Converter,
	Material,
	Weapon_Importer,
	Rigger,
	Face_Shapes,
	Ragdoll,
	Sway,
	Retargeter,
	Arm_Retargeter,
	Anim_Check,
	Hold_Item,
	Send_Movie,
	Lod,
	Gibs,
	Asset_Check,
	Shader_Quality,
	Publish,
	Motion,
}

// What a tool is for, in the order of the work on a game.
Tool_Category :: enum {
	Import,
	Character,
	Animation,
	Model,
	Finish,
}

Tool_Category_Info :: struct {
	name: string,
	// Its key in the GUI settings' "collapsed_categories" object.
	key:  string,
}

// Whether the MotionBricks editor can be opened. It is not listed without.
MOTIONBRICKS :: false
MOTIONBRICKS_DISABLED :: "MotionBricks is disabled in this version."

TOOL_CATEGORIES := [Tool_Category]Tool_Category_Info {
	.Import = {"Import", "import"},
	.Character = {"Character", "character"},
	.Animation = {"Animation", "animation"},
	.Model = {"Model", "model"},
	.Finish = {"Finish", "finish"},
}

Tool_Info :: struct {
	name:     string,
	// What it is for and what one gets, in one plain line: under its name in
	// every list of tools and at the top of its empty window.
	summary:  string,
	// More words it is looked for by, never shown.
	words:    string,
	// Its key in the GUI settings' "pinned_tools" object, and what opens it
	// from outside.
	key:      string,
	category: Tool_Category,
}

TOOLS := [Tool]Tool_Info {
	.Import = {
		name = "Import",
		summary = "Brings models, materials and scenes from Unity, Unreal and Godot into s&box.",
		words = "unity unreal godot game assets models bring in",
		key = "import",
		category = .Import,
	},
	.Convert = {
		name = "Convert",
		summary = "Turns a model, an animation or its materials into the format you need.",
		words = "fbx glb gltf obj vmdl format file material texture",
		key = "convert",
		category = .Import,
	},
	.Weapon = {
		name = "Weapon",
		summary = "Makes a weapon you can hold and fire in s&box out of a 3D model.",
		words = "gun rifle pistol sword melee viewmodel first person",
		key = "weapon_importer",
		category = .Import,
	},
	.Rigger = {
		name = "Rigger",
		summary = "Gives a character bones, so that it can be animated.",
		words = "skeleton bones character humanoid weights skin",
		key = "rigger",
		category = .Character,
	},
	.Face_Shapes = {
		name = "Face shapes",
		summary = "Makes a face talk and smile, with expressions copied from another face.",
		words = "morphs blendshapes talk lips expressions character",
		key = "face_shapes",
		category = .Character,
	},
	.Physics = {
		name = "Physics",
		summary = "Lets a character fall down, be hit, and have hair and clothes that swing.",
		words = "ragdoll hitboxes cloth hair tail jiggle collision character",
		key = "physics",
		category = .Character,
	},
	.Retargeter = {
		name = "Retargeter",
		summary = "Puts an animation made for one character on another.",
		words = "mocap motion capture video stock clips animation character walk run",
		key = "retargeter",
		category = .Animation,
	},
	.Anim_Check = {
		name = "Animation check",
		summary = "Finds shaking, sliding feet, floating and clips that do not join. Puts the balance right.",
		words = "sliding feet fix walk glitch",
		key = "anim_check",
		category = .Animation,
	},
	.Movie_Maker = {
		name = "Movie Maker",
		summary = "Puts animations on the characters of your movie, and things in their hands.",
		words = "hold item cup phone film scene send",
		key = "movie_maker",
		category = .Animation,
	},
	.Lod = {
		name = "LODs and collision",
		summary = "Makes a model fast to draw from afar, and solid to the touch.",
		words = "polygons triangles simplify performance collider hull",
		key = "lod",
		category = .Model,
	},
	.Gibs = {
		name = "Gibs",
		summary = "Cuts a model into pieces, so that it can break or lose its limbs.",
		words = "break shatter destroy pieces fracture",
		key = "gibs",
		category = .Model,
	},
	.Project_Check = {
		name = "Project check",
		summary = "Finds what is missing, broken or unused in your project, and fixes it.",
		words = "errors missing unused duplicate files shader quality",
		key = "project_check",
		category = .Finish,
	},
	.Publish = {
		name = "Publish",
		summary = "Puts your model on sbox.game for everyone to use.",
		words = "upload share sbox.game release",
		key = "publish",
		category = .Finish,
	},
	.Motion = {
		name = "Motion editor",
		summary = "Makes motions for objects in the open s&box scene, such as sitting on a chair or leaning on a wall, and hit reactions, and plays them on a character.",
		key = "motionbricks",
		category = .Animation,
	},
}

Tool_Part_Info :: struct {
	tool:    Tool,
	// What opens it from outside: toolgun-gui --tool KEY, and --window NAME.
	// Scripts, projects and the editor's hook have them written down.
	key:     string,
	window:  string,
	// Its name in the choice at the top of its window, what it is called by
	// itself, which a search finds, and what it does. Empty for the only part
	// of a tool.
	choice:  string,
	name:    string,
	summary: string,
}

TOOL_PARTS := [Tool_Part]Tool_Part_Info {
	.Unity_Importer = {.Import, "unity_importer", "unity", "Unity", "Unity importer", "Brings models, animations and scenes from a Unity project or game into s&box."},
	.Unreal_Importer = {.Import, "unreal_importer", "unreal", "Unreal", "Unreal importer", "Brings models, animations and levels from an Unreal project or game into s&box."},
	.Godot_Importer = {.Import, "godot_importer", "godot", "Godot", "Godot importer", "Brings models, animations and scenes from a Godot project or game into s&box."},
	.Converter = {.Convert, "converter", "convert", "Models and clips", "File converter", "Turns a model or an animation into another kind of file."},
	.Material = {.Convert, "material", "material", "Materials", "Material converter", "Makes s&box materials out of pictures and materials from anywhere."},
	.Weapon_Importer = {tool = .Weapon, key = "weapon_importer", window = "weapon", name = "Weapon Importer"},
	.Rigger = {tool = .Rigger, key = "rigger", window = "rigger"},
	.Face_Shapes = {tool = .Face_Shapes, key = "face_shapes", window = "face"},
	.Ragdoll = {.Physics, "ragdoll", "ragdoll", "Ragdoll", "Ragdoll and hitboxes", "Lets a character fall down limp, and be hit where it is shot."},
	.Sway = {.Physics, "sway", "sway", "Sway", "Sway", "Makes hair, tails and clothes swing by themselves."},
	.Retargeter = {.Retargeter, "retargeter", "retarget", "Character", "Retargeter", "Puts an animation made for one character on another."},
	.Arm_Retargeter = {.Retargeter, "arm_retargeter", "arm", "FPS arms", "Arm Retargeter", "Puts first-person animations on your own arms."},
	.Anim_Check = {tool = .Anim_Check, key = "anim_check", window = "anim"},
	.Hold_Item = {.Movie_Maker, "hold_item", "hold", "Hold item", "Hold item", "Puts a cup, a phone or a tool in a character's hands."},
	.Send_Movie = {.Movie_Maker, "send_movie", "send", "Send animation", "Send to Movie Maker", "Puts an animation on a character in your movie."},
	.Lod = {tool = .Lod, key = "lod", window = "lod"},
	.Gibs = {tool = .Gibs, key = "gibs", window = "gibs"},
	.Asset_Check = {.Project_Check, "asset_check", "check", "Assets", "Asset check", "Finds what is missing, broken or unused in your project, and fixes it."},
	.Shader_Quality = {.Project_Check, "shader_quality", "shader", "Shaders", "Shader quality", "Makes a heavy shader run fast on slower computers too."},
	.Publish = {tool = .Publish, key = "publish", window = "publish"},
	.Motion = {tool = .Motion, key = "motionbricks", window = "motion"},
}

// Whether a tool is offered in lists of tools.
tool_listed :: proc(tool: Tool) -> bool {
	return tool != .Motion || MOTIONBRICKS
}

// "Quit Toolgun? What you changed in Physics and Rigger is not saved."
quit_question :: proc(tools: bit_set[Tool]) -> string {
	names := make([dynamic]string, context.temp_allocator)
	for tool in tools {
		append(&names, TOOLS[tool].name)
	}
	last := pop(&names)
	rest := strings.join(names[:], ", ", context.temp_allocator)
	return fmt.tprintf("Quit Toolgun? What you changed in %s%s%s is not saved.", rest, rest != "" ? " and " : "", last)
}

// What a part of a tool is for, in one plain line.
tool_part_purpose :: proc(part: Tool_Part) -> string {
	info := TOOL_PARTS[part]
	return info.summary != "" ? info.summary : TOOLS[info.tool].summary
}

// A tool asked for from outside, and the part of it when one was named.
Tool_Link :: struct {
	tool: Tool,
	part: Maybe(Tool_Part),
}

// What a key leads to. A part's comes first: "retargeter" is the one for
// characters, as it was before the arms came to it.
tool_link :: proc(key: string) -> (link: Tool_Link, ok: bool) {
	for info, part in TOOL_PARTS {
		if info.key == key {
			return {info.tool, part}, true
		}
	}
	for info, tool in TOOLS {
		if info.key == key {
			return {tool, nil}, true
		}
	}
	return {}, false
}

tool_link_key :: proc(link: Tool_Link) -> string {
	if part, named := link.part.?; named {
		return TOOL_PARTS[part].key
	}
	return TOOLS[link.tool].key
}

// What the name of a window leads to. Every key is one, too.
tool_window_link :: proc(name: string) -> (link: Tool_Link, ok: bool) {
	for info, part in TOOL_PARTS {
		if info.window == name {
			return {info.tool, part}, true
		}
	}
	return tool_link(name)
}

tool_first_part :: proc(tool: Tool) -> Tool_Part {
	for info, part in TOOL_PARTS {
		if info.tool == tool {
			return part
		}
	}
	unreachable()
}

// Whether a search finds a tool: by its name, summary or category, or by the
// name or summary of a part, which part is when its name is the only one found.
tool_found :: proc(tool: Tool, query: string) -> (found: bool, part: Maybe(Tool_Part)) {
	has :: proc(text, query: string) -> bool {
		return strings.contains(strings.to_lower(text, context.temp_allocator), query)
	}
	wanted := strings.to_lower(strings.trim_space(query), context.temp_allocator)
	info := TOOLS[tool]
	found = has(info.name, wanted) || has(info.summary, wanted) || has(TOOL_CATEGORIES[info.category].name, wanted)
	named := 0
	for p, at in TOOL_PARTS {
		if p.tool != tool {
			continue
		}
		if p.name != "" && has(p.name, wanted) {
			named += 1
			part = at
		}
		found ||= has(p.name, wanted) || has(p.summary, wanted)
	}
	if named != 1 {
		part = nil
	}
	return
}

@(private = "file")
PINNED_SETTING :: "pinned_tools"
@(private = "file")
COLLAPSED_SETTING :: "collapsed_categories"
@(private = "file")
PARTS_SETTING :: "tool_parts"

@(private = "file")
setting_object :: proc(settings: jsondoc.Object, key: string) -> (object: jsondoc.Object, found: bool) {
	value, _ := jsondoc.get(settings, key)
	object, found = value.(jsondoc.Object)
	return
}

@(private = "file")
setting_is :: proc(object: jsondoc.Object, key: string, want: bool) -> bool {
	value, _ := jsondoc.get(object, key)
	on, is_bool := value.(bool)
	return is_bool && on == want
}

// Sets one entry of an object in settings, keeping the others as they are.
@(private = "file")
setting_put :: proc(settings: ^jsondoc.Object, object, key: string, value: jsondoc.Value) {
	saved, _ := setting_object(settings^, object)
	jsondoc.set(&saved, key, value)
	jsondoc.set(settings, object, saved)
}

// The tools that are on in GUI settings. A tool never turned on or off is on,
// so a new tool is found where it is useful.
tools_enabled :: proc(settings: jsondoc.Object) -> (enabled: bit_set[Tool]) {
	saved, _ := setting_object(settings, PINNED_SETTING)
	for info, tool in TOOLS {
		if !setting_is(saved, info.key, false) {
			enabled += {tool}
		}
	}
	return
}

tools_set_enabled :: proc(settings: ^jsondoc.Object, tool: Tool, on: bool, allocator := context.allocator) {
	context.allocator = allocator
	setting_put(settings, PINNED_SETTING, TOOLS[tool].key, on)
}

// The categories collapsed in the sidebar, from GUI settings. One never
// collapsed or opened is open.
tools_collapsed :: proc(settings: jsondoc.Object) -> (collapsed: bit_set[Tool_Category]) {
	saved, _ := setting_object(settings, COLLAPSED_SETTING)
	for info, category in TOOL_CATEGORIES {
		if setting_is(saved, info.key, true) {
			collapsed += {category}
		}
	}
	return
}

tools_set_collapsed :: proc(settings: ^jsondoc.Object, category: Tool_Category, on: bool, allocator := context.allocator) {
	context.allocator = allocator
	setting_put(settings, COLLAPSED_SETTING, TOOL_CATEGORIES[category].key, on)
}

// The part a tool opens with: the one chosen last, else its first.
tool_part :: proc(settings: jsondoc.Object, tool: Tool) -> Tool_Part {
	saved, _ := setting_object(settings, PARTS_SETTING)
	value, _ := jsondoc.get(saved, TOOLS[tool].key)
	key, _ := value.(string)
	if link, known := tool_link(key); known && link.tool == tool {
		return link.part.? or_else tool_first_part(tool)
	}
	return tool_first_part(tool)
}

tool_set_part :: proc(settings: ^jsondoc.Object, part: Tool_Part, allocator := context.allocator) {
	context.allocator = allocator
	info := TOOL_PARTS[part]
	setting_put(settings, PARTS_SETTING, TOOLS[info.tool].key, info.key)
}

// What was turned off and collapsed while every part was a tool of its own, in
// other categories: "tools" and "tools_collapsed". It is read once, into the
// settings of today, and removed; reports whether there was any.
//
// A tool is off only when all its parts were, and opens with the first that was
// not. A category is collapsed only when every one its tools came from was.
tools_carry_over :: proc(settings: ^jsondoc.Object, allocator := context.allocator) -> (changed: bool) {
	context.allocator = allocator
	if old, found := setting_object(settings^, "tools"); found {
		changed = true
		if _, known := setting_object(settings^, PINNED_SETTING); !known {
			jsondoc.set(settings, PINNED_SETTING, make(jsondoc.Object))
			for info, tool in TOOLS {
				first: Maybe(Tool_Part)
				for p, part in TOOL_PARTS {
					if p.tool == tool && first == nil && !setting_is(old, p.key, false) {
						first = part
					}
				}
				part, any_on := first.?
				if !any_on {
					setting_put(settings, PINNED_SETTING, info.key, false)
				} else if part != tool_first_part(tool) {
					tool_set_part(settings, part)
				}
			}
		}
		jsondoc.remove(settings, "tools")
	}
	if old, found := setting_object(settings^, "tools_collapsed"); found {
		changed = true
		if _, known := setting_object(settings^, COLLAPSED_SETTING); !known {
			jsondoc.set(settings, COLLAPSED_SETTING, make(jsondoc.Object))
			from := [Tool_Category][]string {
				.Import    = {"importers", "models", "weapons"},
				.Character = {"characters"},
				.Animation = {"animation", "movie_maker"},
				.Model     = {"models"},
				.Finish    = {"project"},
			}
			for keys, category in from {
				all := true
				for key in keys {
					all &&= setting_is(old, key, true)
				}
				if all {
					tools_set_collapsed(settings, category, true)
				}
			}
		}
		jsondoc.remove(settings, "tools_collapsed")
	}
	return
}
