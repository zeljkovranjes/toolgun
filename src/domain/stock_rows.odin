package domain

import "core:fmt"
import "core:slice"
import "core:strings"
import "core:unicode"

// The animations that come with s&box as a person looks for them: by what they
// do, under a name in plain words, and the eight directions or the numbered
// takes of one movement as one row.

Stock_Group :: enum u8 {
	Walk,
	Jump,
	Crouch,
	Sit,
	Climb,
	Swim,
	Weapons,
	Gestures,
	Hit,
	Other,
}

STOCK_GROUP_NAMES := [Stock_Group]string {
	.Walk     = "Walk and run",
	.Jump     = "Jump and fall",
	.Crouch   = "Crouch",
	.Sit      = "Sit",
	.Climb    = "Climb",
	.Swim     = "Swim",
	.Weapons  = "Weapons",
	.Gestures = "Gestures",
	.Hit      = "Hit and die",
	.Other    = "Other",
}

Stock_Row :: struct {
	group:    Stock_Group,
	// "Walk", or "Walk forward" when there is no other one.
	title:    string,
	// The clips of it, and what sets each apart ("forward", "2 left").
	clips:    []int,
	variants: []string,
	// What else it is found by: the real names and words that mean the same.
	words:    string,
	// A character that only has these can already be played.
	starter:  bool,
}

// What one name says.
@(private = "file")
Stock_Read :: struct {
	group:          Stock_Group,
	title, variant: string,
	words:          []string,
}

@(private = "file")
DIRECTIONS := [?][2]string {
	{"n", "forward"}, {"ne", "forward right"}, {"e", "right"}, {"se", "backward right"},
	{"s", "backward"}, {"sw", "backward left"}, {"w", "left"}, {"nw", "forward left"},
	{"c", "middle"}, {"l", "left"}, {"r", "right"}, {"forward", "forward"}, {"backward", "backward"},
	{"back", "backward"}, {"left", "left"}, {"right", "right"}, {"up", "up"}, {"down", "down"}, {"l90", "left 90"}, {"r90", "right 90"},
}

// Words the names run together, longest match first when they are taken apart.
@(private = "file")
PARTS := [?]string {
	"airborne", "ragdoll", "expressions", "crouching", "standing", "examine", "crouch", "ground", "facial", "fidget", "ledge",
	"avatar", "around", "mocap", "hands", "poses", "small", "large", "climb", "raise", "layer", "pose", "idle", "hold", "item", "menu", "lean",
	"walk", "turn", "body", "head", "legs", "arms", "hand", "grab", "pull", "low", "sit", "run", "up", "in",
}

// A word of a name as it is read: shortened ones in full, and "" for the ones
// that say nothing.
@(private = "file")
SAID := [?][2]string {
	{"pose", ""}, {"poses", "poses"}, {"avatar", ""}, {"menu", ""}, {"mocap", ""}, {"layer", ""}, {"entry", "enter"}, {"exit", "end"}, {"default", "normal"},
	{"examine", "look at"}, {"2h", "two hands"}, {"1h", "one hand"}, {"rh", "right hand"}, {"lh", "left hand"}, {"rpg", "rocket launcher"}, {"smg", "SMG"},
	{"physgun", "physics gun"}, {"noclip", "fly"}, {"deploy", "draw"}, {"lf", "left foot"}, {"rf", "right foot"}, {"expressions", "face"}, {"facial", "face"},
}

// What a word is also looked for by.
@(private = "file")
MEANS := [?][2]string {
	{"pistol", "gun handgun weapon shoot"}, {"revolver", "gun handgun weapon shoot"}, {"rifle", "gun weapon shoot"}, {"smg", "gun weapon shoot machine"},
	{"shotgun", "gun weapon shoot"}, {"sniper", "gun rifle weapon shoot"}, {"rpg", "gun weapon shoot bazooka"}, {"physgun", "gun weapon tool"},
	{"weapons", "gun melee sword"}, {"melee", "hit fight sword knife"}, {"punch", "hit fight fist box"}, {"attack", "hit fight shoot fire"}, {"fire", "shoot"},
	{"item", "carry object prop"}, {"throw", "toss grenade"}, {"deploy", "draw equip take out"}, {"block", "guard defend"},
	{"climb", "stairs ladder"}, {"ledge", "climb hang wall"}, {"walk", "move go"}, {"run", "jog move fast"}, {"sprint", "run fast"}, {"jog", "run"},
	{"idle", "stand still wait breathe"}, {"breathe", "idle stand still"}, {"sit", "chair seat bench"}, {"crouch", "duck sneak low"}, {"crouching", "duck sneak low"},
	{"jump", "hop leap"}, {"land", "jump fall"}, {"fall", "drop air"}, {"airborne", "fall air jump"}, {"roll", "dodge"}, {"swim", "water dive"},
	{"noclip", "float hover"}, {"wave", "hello greet hi"}, {"expressions", "emotion mood"}, {"smile", "happy"}, {"examine", "inspect clothes"},
	{"fidget", "wait bored"}, {"death", "die dead"}, {"die", "death dead"}, {"flinch", "hurt hit pain"}, {"turn", "rotate"}, {"camera", "photo picture"},
}

@(private = "file")
GROUPS := [?]struct {
	group: Stock_Group,
	words: string,
} {
	{.Hit, "hit hurt death die dead flinch stagger knocked ragdoll"},
	{.Weapons, "pistol revolver rifle smg shotgun sniper rpg physgun gun weapon weapons melee punch grenade crowbar knife fire reload deploy attack throw aim item camera"},
	{.Gestures, "menu wave greet fidget examine expressions facial dance talk clap point salute eyes"},
	{.Swim, "swim swimming"},
	{.Climb, "climb ledge ladder"},
	{.Sit, "sit sitting"},
	{.Jump, "jump fall land airborne roll slide skid noclip hop"},
	{.Crouch, "crouch crouching duck"},
	{.Walk, "walk run sprint jog idle stand shuffle turn breathe locomotion"},
}

// A clip that is only a part put on top of another: on its own it bends a
// character out of shape.
stock_is_part :: proc(name: string) -> bool {
	lower := strings.to_lower(name, context.temp_allocator)
	for word in ([?]string{"delta", "aimmatrix", "aim_matrix", "skeleton", "feetik", "transformer", "poseadj", "offset", "noise"}) {
		if strings.contains(lower, word) {
			return true
		}
	}
	return false
}

@(private = "file")
said_of :: proc(table: [][2]string, word: string) -> (said: string, found: bool) {
	for pair in table {
		if pair[0] == word {
			return pair[1], true
		}
	}
	return word, false
}

// "holditem" as hold, item; a word that does not come apart whole stays one.
@(private = "file")
part_word :: proc(word: string, out: ^[dynamic]string) {
	at := len(out)
	rest := word
	search: for len(rest) > 0 {
		for part in PARTS {
			if strings.has_prefix(rest, part) {
				append(out, part)
				rest = rest[len(part):]
				continue search
			}
		}
		resize(out, at)
		append(out, word)
		return
	}
}

@(private = "file")
stock_read :: proc(name: string) -> (r: Stock_Read) {
	context.allocator = context.temp_allocator
	// Words: at _ and spaces, and where a capital follows a small letter.
	raw := make([dynamic]string)
	start := 0
	before: rune
	for c, i in name {
		if c == '_' || c == ' ' || c == '-' || c == '.' || unicode.is_upper(c) && unicode.is_lower(before) {
			if i > start {
				append(&raw, strings.to_lower(name[start:i]))
			}
			start = unicode.is_upper(c) ? i : i + 1
		}
		before = c
	}
	if start < len(name) {
		append(&raw, strings.to_lower(name[start:]))
	}
	words, title, variant := make([dynamic]string), make([dynamic]string), make([dynamic]string)
	for word in raw {
		if side, is := said_of(DIRECTIONS[:], word); is {
			append(&variant, side)
			continue
		}
		if word[0] >= '0' && word[0] <= '9' && word != "2h" && word != "1h" {
			number := strings.trim_left(word, "0")
			append(&variant, number == "" ? "0" : number)
			continue
		}
		from := len(words)
		if _, known := said_of(SAID[:], word); known {
			append(&words, word)
		} else {
			part_word(word, &words)
		}
		for part in words[from:] {
			if said, _ := said_of(SAID[:], part); said != "" {
				append(&title, said)
			}
		}
	}
	r.group = .Other
	find: for g in GROUPS {
		for word in strings.fields(g.words) {
			if slice.contains(words[:], word) {
				r.group = g.group
				break find
			}
		}
	}
	text := strings.join(title[:], " ")
	if text == "" {
		text = name
	}
	r.title = strings.concatenate({strings.to_upper(text[:1]), text[1:]})
	r.variant = strings.join(variant[:], " ")
	r.words = words[:]
	return
}

// The rows of the clips named, those of leave left out, in the order of the
// groups and their names.
stock_rows :: proc(names: []string, leave: []bool = nil, allocator := context.allocator) -> []Stock_Row {
	Made :: struct {
		row:      Stock_Row,
		clips:    [dynamic]int,
		variants: [dynamic]string,
		words:    strings.Builder,
	}
	made := make([dynamic]Made, context.temp_allocator)
	at := make(map[string]int, len(names), context.temp_allocator)
	for name, i in names {
		if leave != nil && leave[i] || name == "" {
			continue
		}
		r := stock_read(name)
		key := fmt.tprint(int(r.group), r.title)
		k, has := at[key]
		if !has {
			k = len(made)
			at[key] = k
			append(&made, Made{row = {group = r.group, title = r.title}, clips = make([dynamic]int, context.temp_allocator), variants = make([dynamic]string, context.temp_allocator), words = strings.builder_make(context.temp_allocator)})
			for word in r.words {
				if more, known := said_of(MEANS[:], word); known {
					fmt.sbprint(&made[k].words, more, "")
				}
				fmt.sbprint(&made[k].words, word, "")
			}
		}
		append(&made[k].clips, i)
		append(&made[k].variants, r.variant)
		fmt.sbprint(&made[k].words, name, "")
	}
	// What a game needs first; of several for one of them, the first there is.
	STARTER := [?][]string{{"Idle normal", "Idle"}, {"Walk"}, {"Run"}, {"Jump", "Jump standing"}, {"Crouch idle", "Crouch idle normal"}, {"Crouch", "Crouch walk"}}
	for wanted in STARTER {
		look: for title in wanted {
			for &m in made {
				if m.row.title == title {
					m.row.starter = true
					break look
				}
			}
		}
	}
	slice.stable_sort_by(made[:], proc(a, b: Made) -> bool {
		if a.row.group != b.row.group {
			return a.row.group < b.row.group
		}
		if a.row.starter != b.row.starter {
			return a.row.starter
		}
		return a.row.title < b.row.title
	})
	out := make([]Stock_Row, len(made), allocator)
	for &m, i in made {
		// By direction as they turn round, and takes by number.
		for k in 1 ..< len(m.clips) {
			for j := k; j > 0 && variant_rank(m.variants[j]) < variant_rank(m.variants[j - 1]); j -= 1 {
				m.clips[j], m.clips[j - 1] = m.clips[j - 1], m.clips[j]
				m.variants[j], m.variants[j - 1] = m.variants[j - 1], m.variants[j]
			}
		}
		out[i] = m.row
		out[i].clips = slice.clone(m.clips[:], allocator)
		out[i].variants = make([]string, len(m.variants), allocator)
		for v, k in m.variants {
			out[i].variants[k] = strings.clone(v, allocator)
		}
		title := m.row.title
		// Alone it says which way; a number would say nothing.
		if v := m.variants[0]; len(m.clips) == 1 && v != "" && !(v[0] >= '0' && v[0] <= '9') {
			title = fmt.tprintf("%s %s", title, v)
		}
		out[i].title = strings.clone(title, allocator)
		out[i].words = strings.clone(strings.to_string(m.words), allocator)
	}
	return out
}

@(private = "file")
variant_rank :: proc(v: string) -> int {
	for direction, k in DIRECTIONS {
		if direction[1] == v {
			return k
		}
	}
	number := 0
	for c in v {
		if c < '0' || c > '9' {
			break
		}
		number = number * 10 + int(c - '0')
	}
	return number + len(DIRECTIONS)
}

// How many there are of a row in words: "8 directions", "3 takes", "" for one.
stock_row_count :: proc(r: Stock_Row, allocator := context.allocator) -> string {
	if len(r.clips) < 2 {
		return ""
	}
	numbered := false
	for v in r.variants {
		numbered ||= v == "" || v[0] >= '0' && v[0] <= '9'
	}
	return fmt.aprintf(numbered ? "%d takes" : "%d directions", len(r.clips), allocator = allocator)
}

// Whether a row is meant by every word looked for.
stock_row_fits :: proc(r: Stock_Row, query: string) -> bool {
	words := strings.fields(strings.to_lower(query, context.temp_allocator), context.temp_allocator)
	title := strings.to_lower(r.title, context.temp_allocator)
	known := strings.to_lower(r.words, context.temp_allocator)
	for word in words {
		if !strings.contains(title, word) && !strings.contains(known, word) {
			return false
		}
	}
	return true
}
