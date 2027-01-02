package presenters

import "core:strings"

import "../domain"

// What a search of everything finds besides the tools: their settings, by the
// words a person would use for them.
Setting :: struct {
	name:    string,
	// More words for it, never shown.
	words:   string,
	part:    Tool_Part,
	// The page or step it is on, where a tool has them, the section it is
	// folded in and its control, by their ids in the window. A page that opens by
	// itself has no control to look for.
	page:    string,
	section: string,
	control: string,
}

Found :: union {
	Tool_Link,
	^Setting,
}

FOUND_MOST :: 14

@(private = "file")
fit :: proc(text, query: string) -> int {
	return domain.suggest_score(strings.to_lower(text, context.temp_allocator), 0, query)
}

// What a query finds, the best first: tools by their names, then settings, then
// tools by what they do. Nothing typed finds every tool in its order.
find_all :: proc(typed: string, allocator := context.temp_allocator) -> []Found {
	query := strings.to_lower(strings.trim_space(typed), context.temp_allocator)
	out := make([dynamic]Found, allocator)
	scores := make([dynamic]int, context.temp_allocator)
	put :: proc(out: ^[dynamic]Found, scores: ^[dynamic]int, f: Found, score: int) {
		at := len(out)
		for at > 0 && scores[at - 1] < score {
			at -= 1
		}
		inject_at(out, at, f)
		inject_at(scores, at, score)
	}
	for info, tool in TOOLS {
		if !tool_listed(tool) {
			continue
		}
		if query == "" {
			append(&out, Found(Tool_Link{tool = tool}))
			continue
		}
		best := Found(Tool_Link{tool = tool})
		score := fit(info.name, query) * 2
		for p, part in TOOL_PARTS {
			if p.tool != tool || p.name == "" {
				continue
			}
			if s := fit(p.name, query) * 2; s > score {
				best, score = Tool_Link{tool, part}, s
			}
		}
		// What it does and is called elsewhere counts only for whole words, and
		// still before a setting of that name.
		if s := fit(info.words, query); score < s && s >= 400 {
			score = s * 2 - 1
		}
		if s := fit(info.summary, query); score == 0 && s >= 400 {
			score = s / 2
		}
		if score > 0 {
			put(&out, &scores, best, score)
		}
	}
	if query != "" {
		for &s in SETTINGS {
			score := fit(s.name, query)
			if w := fit(s.words, query); w >= 400 {
				score = max(score, w - 50)
			}
			// Letters that only happen to come in this order find too much.
			if score >= 200 {
				put(&out, &scores, &s, score)
			}
		}
		resize(&out, min(len(out), FOUND_MOST))
	}
	return out[:]
}

// The settings a search finds. Their ids are those of the windows.
SETTINGS := [?]Setting {
	{"Levels of detail", "lod reduce polygons far distance performance", .Lod, "", "lod-levels-section", "lod-make-levels"},
	{"Collision of a model", "physics hull box shape solid", .Lod, "", "lod-collision-section", "lod-collision"},
	{"Surface of a model", "material physics sound wood metal", .Lod, "", "lod-collision-section", "lod-surface"},
	{"Weight of a ragdoll", "mass kg heavy body", .Ragdoll, "", "ragdoll-fit-section", "ragdoll-mass"},
	{"Joint limits", "ragdoll angle bend stiff", .Ragdoll, "", "ragdoll-fit-section", "ragdoll-mode"},
	{"Hitboxes", "shoot damage head body parts", .Ragdoll, "", "ragdoll-fine-section", "ragdoll-hitboxes"},
	{"Limbs that come off", "gore dismember cut", .Ragdoll, "", "ragdoll-fine-section", "ragdoll-full-body"},
	{"Same on the other side", "mirror symmetry left right", .Ragdoll, "", "ragdoll-body-section", "ragdoll-mirror"},
	{"Add a swinging part", "hair tail cloth cape jiggle bones", .Sway, "", "", "sway-add"},
	{"How a model breaks", "gibs pieces shatter destroy fracture", .Gibs, "", "gibs-cut-section", "gibs-preset"},
	{"Number of pieces", "gibs count parts", .Gibs, "", "gibs-cut-section", "gibs-parts"},
	{"Inside of the pieces", "gibs material wall hollow", .Gibs, "", "gibs-inside-section", "gibs-wall"},
	{"Sound when it breaks", "gibs noise audio", .Gibs, "", "gibs-breaking-section", "gibs-sound"},
	{"Put together face shapes", "blendshapes visemes morphs lip", .Face_Shapes, "", "", "face-weight"},
	{"File format", "fbx obj gltf glb vmdl convert", .Converter, "", "", "converter-format"},
	{"A file for each clip", "split separate clips convert", .Converter, "", "", "converter-split-clips"},
	{"Animation only", "no mesh skeleton convert", .Converter, "", "", "converter-animation-only"},
	{"Largest texture", "size resolution 2k 1k material", .Material, "", "", "material-size"},
	{"Normal map direction", "opengl directx green flip bump", .Material, "", "material-fine", "material-normal"},
	{"Ignore alpha", "transparency see through material", .Material, "", "material-fine", "material-no-alpha"},
	{"Player's setting a shader follows", "quality graphics performance shader", .Shader_Quality, "", "", "shader-follow"},
	{"Kind of weapon", "pistol rifle melee type gun", .Weapon_Importer, "weapon", "", "weapon-type"},
	{"How a weapon is held", "holdtype grip pose", .Weapon_Importer, "weapon", "weapon-hold-section", "weapon-hold"},
	{"Size of a weapon", "scale length inches", .Weapon_Importer, "weapon", "weapon-size-section", "weapon-length"},
	{"Eye of the player", "camera fov viewmodel first person", .Weapon_Importer, "weapon", "weapon-eye-section", "weapon-eye-6"},
	{"Hand on the trigger", "finger grip support hand", .Weapon_Importer, "grip", "", "weapon-trigger"},
	{"Citizen or human", "character body held by", .Weapon_Importer, "weapon", "", "weapon-character"},
	{"Save first-person clips into a model", "arms output viewmodel", .Arm_Retargeter, "", "", "arm-output-mode"},
	{"Frames a second of arm clips", "fps sample rate", .Arm_Retargeter, "", "arm-options-section", "arm-fps"},
	{"Stock clips", "animations of s&box walk run jump idle free", .Retargeter, "stock", "", "stock-clip-search"},
	{"Smart Port", "animgraph graph whole animation setup citizen copy animations events", .Retargeter, "smart-port", "", ""},
	{"Motion capture", "mocap video record webcam", .Retargeter, "mocap", "", ""},
	{"ActionMesh", "video words text prompt generate animation ai", .Retargeter, "actionmesh", "", ""},
	{"Two characters that touch", "duo pair hug fight handshake together", .Retargeter, "duo", "", ""},
	{"Speed of a clip", "faster slower playback", .Retargeter, "clips", "retarget-finish-speed-group", "retarget-finish-reverse"},
	{"Root motion", "in place travel walk forward", .Retargeter, "clips", "retarget-motion-group", "retarget-root-motion"},
	{"Loop a clip", "repeat cycle seamless", .Retargeter, "clips", "retarget-loop-group", "retarget-loop"},
	{"Feet on the ground", "floor ground sliding", .Retargeter, "clips", "retarget-ground-group", "retarget-finish-ground"},
	{"Split a clip", "cut pieces markers", .Retargeter, "clips", "retarget-split-group", "retarget-split-edit"},
	{"Reach of arms and legs", "limb reach hands ik length", .Retargeter, "options", "retarget-reach-group", "retarget-reach"},
	{"Hold standing feet still", "plant foot contact sliding lock", .Retargeter, "options", "retarget-feet-group", "retarget-plant"},
	{"Footstep events", "sound steps walk", .Retargeter, "options", "retarget-feet-group", "retarget-footsteps"},
	{"Mirrored clip", "left right swap flip", .Retargeter, "files", "retarget-source-group", "retarget-mirror"},
	{"Ragdoll while rigging", "physics hitboxes rigger save", .Rigger, "save", "", "rigger-ragdoll"},
	{"Strip the old skeleton", "remove existing bones rig", .Rigger, "file", "", "rigger-strip-rig"},
	{"Hand model for fingers", "finger detection ai", .Rigger, "hands", "", "rigger-hand-model"},
	{"What they do with an item", "drink eat phone smoke read aim hold", .Hold_Item, "", "", "hold-tile"},
	{"What may slide or float", "limits tolerance animation check", .Anim_Check, "", "anim-limits", "anim-use"},
	{"Project or one model", "contract rules check assets", .Asset_Check, "", "", "check-contract-mode"},
	{"Licence of a published model", "license rights", .Publish, "", "", "publish-licence"},
	{"Address of a published model", "ident url name", .Publish, "", "", "publish-ident"},
}
