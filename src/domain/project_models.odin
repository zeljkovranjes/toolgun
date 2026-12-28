package domain

import "core:slice"
import "core:strings"

import "../formats/model"
import "assetcheck"

// The open project's models as every tool lists them: what each is, what it
// has, and which of them a tool takes, needs work on, and shows first.

Model_Kind :: enum u8 {
	Prop,
	Character,
	// First-person arms: both hands and no legs.
	Arms,
	Weapon,
	Clothing,
	// Bones that are no person's: a chair that turns, an animal.
	Other_Rig,
	// What another model breaks into.
	Piece,
	// A mesh file no model uses yet.
	Mesh_File,
	Shader,
	// What the Weapon Importer kept of a weapon it made.
	Weapon_Setup,
}

Model_Mark :: enum u8 {
	Collision,
	Lods,
	Ragdoll,
	Hitboxes,
	Sway,
	Jiggle,
	Breakable,
	Morphs,
	Animations,
	Not_Compiled,
}

Known :: enum u8 {
	Unknown,
	No,
	Yes,
}

Project_Model_Row :: struct {
	// The file a tool opens, and its s&box path.
	path, asset:       string,
	name, folder:      string,
	// The mesh file a model is made of, "" when it is not in the project.
	mesh:              string,
	// The editor's picture of it, and of a file without one of its own the
	// model's it was made into.
	thumb:             string,
	kind:              Model_Kind,
	marks:             bit_set[Model_Mark],
	bones:             Known,
	// -1 when not known.
	triangles:         int,
	// Times scenes and prefabs place it (materials that use a shader), and
	// how many of those draw it without a Prop.
	uses:              int,
	uses_without_prop: int,
	library:           bool,
	// Only its compiled file is there.
	compiled_only:     bool,
	// The file it was made from is gone.
	missing:           bool,
	modified:          i64,
}

// What a tool lists.
Model_List_Spec :: struct {
	kinds:    bit_set[Model_Kind],
	// Listed before the others.
	first:    bit_set[Model_Kind],
	// Only with these.
	has:      bit_set[Model_Mark],
	// Marks a row shows, and those a model needs work without.
	shows:    bit_set[Model_Mark],
	missing:  bit_set[Model_Mark],
	// Needs bones; opens one that is only compiled.
	bones:    bool,
	compiled: bool,
	// Says how many triangles each has and can put the most first.
	triangles: bool,
	// Files it reads, all when empty.
	reads:    []string,
}

// Groups left out until they are asked for.
Model_List_Hidden :: enum u8 {
	Pieces,
	Libraries,
	Compiled_Only,
}

Model_List_View :: struct {
	search:       string,
	needs_work:   bool,
	// Needs work for lack of this one only.
	gap:          Maybe(Model_Mark),
	by_triangles: bool,
	shown:        bit_set[Model_List_Hidden],
}

// What a tool would give a model that it has not. Without its compiled file
// some is not known, and is not asked for.
model_needs :: proc(row: Project_Model_Row, spec: Model_List_Spec) -> (needs: bit_set[Model_Mark]) {
	for mark in spec.missing - row.marks {
		wanted := true
		#partial switch mark {
		case .Lods:
			wanted = row.triangles >= assetcheck.LOD_TRIANGLES
		case .Collision:
			// A model with bones has a ragdoll instead, and nothing is hit by
			// what is worn or held.
			wanted = row.kind == .Prop && row.bones == .No
		case .Breakable:
			// Guns and doors stay whole unless one is opened on purpose.
			wanted = row.kind == .Prop
		case .Ragdoll, .Hitboxes, .Morphs:
			wanted = row.kind == .Character
		}
		if wanted {
			needs += {mark}
		}
	}
	return
}

// Whether a tool can open a model at all; listed says it is so without
// asking for a hidden group, which hidden names otherwise.
model_listed :: proc(row: Project_Model_Row, spec: Model_List_Spec) -> (takes: bool, hidden: Maybe(Model_List_Hidden)) {
	if spec.has - row.marks != {} || row.compiled_only && !spec.compiled || spec.bones && row.bones == .No {
		return
	}
	switch {
	case row.kind in spec.kinds:
	case row.kind == .Piece && .Prop in spec.kinds:
		hidden = .Pieces
	case row.kind == .Prop && spec.bones && row.bones == .Unknown:
		// Never compiled: it can be a character as well.
	case:
		return
	}
	if len(spec.reads) > 0 && !row.compiled_only && !model_reads(row.path, spec.reads) {
		return
	}
	switch {
	case row.compiled_only:
		hidden = .Compiled_Only
	case row.library:
		hidden = .Libraries
	}
	return true, hidden
}

@(private = "file")
model_reads :: proc(path: string, reads: []string) -> bool {
	for extension in reads {
		if len(path) > len(extension) && strings.equal_fold(path[len(path) - len(extension):], extension) {
			return true
		}
	}
	return false
}

// Whether every word of a search is in the name or the folder.
model_found :: proc(row: Project_Model_Row, search: string) -> bool {
	words := search
	for word in strings.fields_iterator(&words) {
		if !contains_fold(row.name, word) && !contains_fold(row.folder, word) {
			return false
		}
	}
	return true
}

@(private = "file")
contains_fold :: proc(text, part: string) -> bool {
	for at in 0 ..= len(text) - len(part) {
		if strings.equal_fold(text[at:][:len(part)], part) {
			return true
		}
	}
	return false
}

// The rows a tool's list shows, in order, by their place in rows: what needs
// work, then what is used most, then by name. hidden counts what the groups
// not asked for would add, and total what the tool takes before the search
// and the filter.
model_list :: proc(rows: []Project_Model_Row, spec: Model_List_Spec, view: Model_List_View, allocator := context.allocator) -> (shown: []int, hidden: [Model_List_Hidden]int, total, working: int) {
	Entry :: struct {
		index:  int,
		// Smaller comes first.
		group:  int,
		number: int,
		name, folder: string,
	}
	entries := make([dynamic]Entry, context.temp_allocator)
	for row, i in rows {
		takes, group := model_listed(row, spec)
		if !takes {
			continue
		}
		if g, is_hidden := group.?; is_hidden {
			hidden[g] += 1
			if g not_in view.shown {
				continue
			}
		}
		needs := model_needs(row, spec)
		total += 1
		working += needs != {} ? 1 : 0
		if view.needs_work {
			if gap, only := view.gap.?; only ? gap not_in needs : needs == {} {
				continue
			}
		}
		if !model_found(row, view.search) {
			continue
		}
		e := Entry{index = i, number = -row.uses, name = row.name, folder = row.folder}
		if view.by_triangles {
			e.number = -row.triangles
		} else {
			e.group = needs != {} ? 0 : 1
		}
		if spec.first != {} && row.kind not_in spec.first {
			e.group += 2
		}
		if row.missing || spec.bones && row.bones == .Unknown {
			e.group += 4
		}
		append(&entries, e)
	}
	slice.sort_by(entries[:], proc(a, b: Entry) -> bool {
		switch {
		case a.group != b.group:
			return a.group < b.group
		case a.number != b.number:
			return a.number < b.number
		case a.name != b.name:
			return a.name < b.name
		}
		return a.folder < b.folder || a.folder == b.folder && a.index < b.index
	})
	shown = make([]int, len(entries), allocator)
	for e, i in entries {
		shown[i] = e.index
	}
	return
}

// The folder to show beside each name in a small list. Where names are the
// same, what all their folders start with is left out: the start of a note is
// what there is room for. twice says which those are.
model_folder_notes :: proc(rows: []Project_Model_Row, shown: []int, allocator := context.allocator) -> (notes: []string, twice: []bool) {
	notes, twice = make([]string, len(shown), allocator), make([]bool, len(shown), allocator)
	groups := make(map[string][dynamic]int, context.temp_allocator)
	for index, i in shown {
		notes[i] = rows[index].folder
		name := strings.to_lower(rows[index].name, context.temp_allocator)
		if name not_in groups {
			groups[name] = make([dynamic]int, context.temp_allocator)
		}
		append(&groups[name], i)
	}
	for _, same in groups {
		if len(same) < 2 {
			continue
		}
		start := notes[same[0]]
		for i in same[1:] {
			at := 0
			for at < min(len(start), len(notes[i])) && start[at] == notes[i][at] {
				at += 1
			}
			start = start[:at]
		}
		// Whole folders only.
		cut := strings.last_index_byte(start, '/') + 1
		for i in same {
			notes[i], twice[i] = notes[i][cut:], true
		}
	}
	return
}

// ---- whose bones a model has ----------------------------------------------------------------

Skeleton_Body :: struct {
	// A whole person's.
	human:   bool,
	// Both hands with their fingers and no legs; fingers says its meshes hang
	// on them, as arms do and a weapon made for those arms need not.
	arms:    bool,
	fingers: bool,
}

// By the bones' names and parents, as the presets have them. drawn says which
// bones a mesh hangs on. A piece of clothing has some of a person's bones,
// never a head, both hands and both feet.
skeleton_body :: proc(skeleton: Skeleton, drawn: []bool, presets: []Preset) -> (body: Skeleton_Body) {
	if len(skeleton.bones) < 10 || model.deformation_cloud(skeleton) {
		return
	}
	for preset in presets {
		m := preset_mapping(preset, skeleton)
		whole := true
		for role in ([?]Role{.Hips, .Head, .Hand_L, .Hand_R, .Foot_L, .Foot_R}) {
			whole &&= m.bones[role] >= 0
		}
		if whole && core_mapped(m) >= PRESET_MIN_CORE && mapping_violations(m, skeleton) == 0 {
			return {human = true}
		}
	}
	bones := make([]Arm_Bone, len(skeleton.bones), context.temp_allocator)
	legs, feet, heads, named_hands := 0, 0, 0, 0
	for b, i in skeleton.bones {
		bones[i] = {b.name, b.parent, {b.rest.translation, b.rest.rotation}}
		legs += bone_named(b.name, {"thigh", "calf", "shin", "leg", "knee"}) ? 1 : 0
		feet += bone_named(b.name, {"foot", "ankle"}) ? 1 : 0
		heads += bone_named(b.name, {"head"}) ? 1 : 0
		named_hands += bone_named(b.name, {"hand", "wrist"}) && !(b.parent >= 0 && bone_named(skeleton.bones[b.parent].name, {"hand", "wrist"})) ? 1 : 0
	}
	rig := arm_skeleton_from(bones, context.temp_allocator)
	hands := detect_hands(rig, nil, context.temp_allocator).hands
	fingered := len(hands) == 2
	for h in hands {
		fingered &&= len(h.digits) >= 3 && (h.forearm >= 0 || h.upper_arm >= 0)
		for digit in h.digits {
			for bone in digit.segments {
				body.fingers ||= bone < len(drawn) && drawn[bone]
			}
		}
	}
	// Compiling drops the bones that move no point, such as a knee between two
	// twist bones, so what is between hands, feet and head is not asked for.
	if (len(hands) == 2 || named_hands == 2) && legs >= 4 && feet >= 2 && heads > 0 {
		return {human = true}
	}
	body.arms = fingered && legs + feet == 0
	body.fingers &&= body.arms
	return
}

@(private = "file")
bone_named :: proc(name: string, parts: []string) -> bool {
	for part in parts {
		if contains_fold(name, part) {
			return true
		}
	}
	return false
}
