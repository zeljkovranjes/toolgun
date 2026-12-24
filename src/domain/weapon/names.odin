package weapon

import "core:fmt"
import "core:slice"
import "core:strings"
import "core:unicode"
import "core:unicode/utf8"

@(private = "file")
TOKEN_PREFIXES := [?]string{"mixamorig", "armature", "rootnode", "scene", "valvebiped"}

// A clip's name as people read it: an FBX take's "Armature|Armature|Idle"
// shows as "Idle".
clip_label :: proc(name: string) -> string {
	sep := strings.last_index_byte(name, '|')
	if sep >= 0 && sep < len(name) - 1 {
		return strings.trim_space(name[sep + 1:])
	}
	return name
}

// Lower-case tokens of a bone, mesh or clip name: "tag_MagazineLeft01" is
// tag, magazine, left, 01. What follows the last | or : is kept, and rig
// prefixes (mixamorig, armature...) are dropped.
split_tokens :: proc(name: string, allocator := context.temp_allocator) -> []string {
	context.allocator = allocator
	clean := strings.trim_space(name)
	if clean == "" {
		return nil
	}
	sep := strings.last_index_any(clean, "|:")
	if sep >= 0 && sep < len(clean) - 1 {
		clean = clean[sep + 1:]
	}
	runes := utf8.string_to_runes(clean, context.temp_allocator)
	tokens := make([dynamic]string)
	b := strings.builder_make(context.temp_allocator)
	flush :: proc(b: ^strings.Builder, tokens: ^[dynamic]string) {
		if strings.builder_len(b^) > 0 {
			t := strings.to_lower(strings.to_string(b^))
			skip := false
			for p in TOKEN_PREFIXES {
				if t == p {
					skip = true
				}
			}
			if !skip {
				append(tokens, t)
			}
		}
		strings.builder_reset(b)
	}
	for c, i in runes {
		if !(unicode.is_letter(c) || unicode.is_digit(c)) {
			flush(&b, &tokens)
			continue
		}
		if strings.builder_len(b) > 0 {
			prev := runes[i - 1]
			lower_to_upper := unicode.is_lower(prev) && unicode.is_upper(c)
			letter_digit := unicode.is_letter(prev) != unicode.is_letter(c)
			acronym_end := unicode.is_upper(prev) && unicode.is_upper(c) && i + 1 < len(runes) && unicode.is_lower(runes[i + 1])
			if lower_to_upper || letter_digit || acronym_end {
				flush(&b, &tokens)
			}
		}
		strings.write_rune(&b, c)
	}
	flush(&b, &tokens)
	return tokens[:]
}

// A token equals an alias, or starts with an alias of five letters or more.
has_token :: proc(tokens: []string, aliases: ..string) -> bool {
	for t in tokens {
		for a in aliases {
			if t == a || (len(a) >= 5 && strings.has_prefix(t, a)) {
				return true
			}
		}
	}
	return false
}

joined_tokens :: proc(tokens: []string, allocator := context.temp_allocator) -> string {
	return strings.concatenate(tokens, allocator)
}

contains_token :: proc(tokens: []string, t: string) -> bool {
	return slice.contains(tokens, t)
}

// ---- animation roles ----

Animation_Role :: enum u8 {
	Unknown,
	Idle,
	Fire,
	Fire_Empty,
	Reload,
	Tactical_Reload,
	Empty_Reload,
	Draw,
	Holster,
	Inspect,
	Sprint,
	Walk,
	Ads,
	Ads_Fire,
	Melee,
	Bolt,
	Jam,
	Unjam,
	Ads_Out,
	Ads_Idle,
	Reload_Start,
	Reload_Insert,
	Reload_End,
	Attack2,
	Block_Start,
	Block,
	Block_End,
	Use,
	Use_Start,
	Use_Loop,
	Use_End,
	Throw,
}

// The roles in the order the editor shows them.
ROLES_ALL := [?]Animation_Role {
	.Idle, .Fire, .Fire_Empty, .Reload, .Tactical_Reload, .Empty_Reload, .Reload_Start, .Reload_Insert, .Reload_End, .Draw, .Holster,
	.Inspect, .Sprint, .Walk, .Ads, .Ads_Idle, .Ads_Out, .Ads_Fire,
	.Melee, .Attack2, .Block_Start, .Block, .Block_End,
	.Use, .Use_Start, .Use_Loop, .Use_End, .Throw,
	.Bolt, .Jam, .Unjam,
}

ROLES_REQUIRED := [?]Animation_Role{.Fire, .Reload}

// The role's name as the library prints it (AnimationRole.ToString).
role_name :: proc(r: Animation_Role) -> string {
	switch r {
	case .Unknown: return "Unknown"
	case .Idle: return "Idle"
	case .Fire: return "Fire"
	case .Fire_Empty: return "FireEmpty"
	case .Reload: return "Reload"
	case .Tactical_Reload: return "TacticalReload"
	case .Empty_Reload: return "EmptyReload"
	case .Draw: return "Draw"
	case .Holster: return "Holster"
	case .Inspect: return "Inspect"
	case .Sprint: return "Sprint"
	case .Walk: return "Walk"
	case .Ads: return "Ads"
	case .Ads_Fire: return "AdsFire"
	case .Melee: return "Melee"
	case .Bolt: return "Bolt"
	case .Jam: return "Jam"
	case .Unjam: return "Unjam"
	case .Ads_Out: return "AdsOut"
	case .Ads_Idle: return "AdsIdle"
	case .Reload_Start: return "ReloadStart"
	case .Reload_Insert: return "ReloadInsert"
	case .Reload_End: return "ReloadEnd"
	case .Attack2: return "Attack2"
	case .Block_Start: return "BlockStart"
	case .Block: return "Block"
	case .Block_End: return "BlockEnd"
	case .Use: return "Use"
	case .Use_Start: return "UseStart"
	case .Use_Loop: return "UseLoop"
	case .Use_End: return "UseEnd"
	case .Throw: return "Throw"
	}
	return "Unknown"
}

// The lower-case key the baked data and the CLI use ("reloadinsert").
role_key :: proc(r: Animation_Role, allocator := context.temp_allocator) -> string {
	return strings.to_lower(role_name(r), allocator)
}

role_from_key :: proc(key: string) -> (Animation_Role, bool) {
	for r in Animation_Role {
		if strings.equal_fold(role_name(r), key) {
			return r, true
		}
		if strings.equal_fold(role_label(r), key) {
			return r, true
		}
	}
	return .Unknown, false
}

role_label :: proc(r: Animation_Role) -> string {
	#partial switch r {
	case .Fire_Empty: return "Fire Empty"
	case .Tactical_Reload: return "Tactical Reload"
	case .Empty_Reload: return "Empty Reload"
	case .Ads: return "ADS"
	case .Ads_Out: return "ADS Out"
	case .Ads_Idle: return "ADS Idle"
	case .Reload_Start: return "Reload Start"
	case .Reload_Insert: return "Insert Shell"
	case .Reload_End: return "Reload End"
	case .Ads_Fire: return "ADS Fire"
	case .Bolt: return "Bolt / Charge"
	case .Attack2: return "Heavy Attack"
	case .Block_Start: return "Block Start"
	case .Block_End: return "Block End"
	case .Use_Start: return "Use Start"
	case .Use_Loop: return "Use Loop"
	case .Use_End: return "Use End"
	}
	return role_name(r)
}

role_label_for :: proc(r: Animation_Role, t: Weapon_Type) -> string {
	return r == .Fire && !is_firearm(t) ? "Attack" : role_label(r)
}

role_applies_to :: proc(r: Animation_Role, t: Weapon_Type) -> bool {
	firearm := is_firearm(t)
	custom := t == .Custom
	#partial switch r {
	case .Fire_Empty, .Reload, .Tactical_Reload, .Empty_Reload, .Reload_Start, .Reload_Insert, .Reload_End, .Ads_Fire, .Bolt, .Jam, .Unjam, .Melee:
		return firearm
	case .Block_Start, .Block, .Block_End, .Attack2:
		return !firearm || custom
	case .Use, .Use_Start, .Use_Loop, .Use_End:
		return t == .Item || t == .Throwable || t == .Unarmed || custom
	}
	return true
}

role_has_variants :: proc(r: Animation_Role) -> bool {
	return r == .Fire || r == .Melee || r == .Attack2
}

role_is_shell_reload :: proc(r: Animation_Role) -> bool {
	return r == .Reload_Start || r == .Reload_Insert || r == .Reload_End
}

role_loops :: proc(r: Animation_Role) -> bool {
	return r == .Idle || r == .Sprint || r == .Walk || r == .Ads_Idle || r == .Block || r == .Use_Loop
}

role_fallback :: proc(r: Animation_Role) -> (Animation_Role, bool) {
	#partial switch r {
	case .Tactical_Reload, .Empty_Reload: return .Reload, true
	case .Reload: return .Reload_Insert, true
	case .Fire_Empty, .Ads_Fire: return .Fire, true
	case .Ads, .Walk, .Inspect: return .Idle, true
	case .Sprint: return .Walk, true
	case .Unjam: return .Bolt, true
	}
	return .Unknown, false
}

// The citizen/human animgraph bool that triggers the role in game, or "".
role_graph_trigger :: proc(r: Animation_Role) -> string {
	#partial switch r {
	case .Fire, .Ads_Fire, .Fire_Empty: return "b_attack"
	case .Reload, .Tactical_Reload, .Empty_Reload, .Reload_Start, .Reload_Insert, .Reload_End: return "b_reload"
	case .Draw: return "b_deploy"
	}
	return ""
}

Animation_Perspective :: enum u8 {
	Any,
	First_Person,
	Third_Person,
}

Animation_Guess :: struct {
	animation:   string,
	role:        Animation_Role,
	confidence:  f32,
	reason:      string,
	perspective: Animation_Perspective,
}

Animation_Motion_Hint :: struct {
	duration:        f32,
	magazine_travel: f32,
	bolt_travel:     f32,
	root_travel:     f32,
	max_bone_motion: f32,
}

@(private = "file")
Rule :: struct {
	role:     Animation_Role,
	any:      []string,
	joined:   []string,
	requires: []string,
	excludes: []string,
	weight:   f32,
}

@(private = "file")
AIM_TOKENS := []string{"ads", "aim", "aiming", "iron", "ironsight", "ironsights", "sight", "sights", "zoom", "scope"}
@(private = "file")
AIM_LOOP_TOKENS := []string{"idle", "loop", "hold", "pose", "static", "aiming", "breathing", "breath"}
@(private = "file")
AIM_OUT_TOKENS := []string{"out", "exit", "end", "lower", "leave", "stop", "release"}

@(private = "file")
RULES := []Rule {
	{.Ads_Fire, {"fire", "shoot", "shot", "attack", "firing"}, {"adsfire", "aimfire", "ironfire", "firead", "fireaim", "fireiron", "sightfire", "scopefire"}, {"ads", "aim", "iron", "ironsight", "ironsights", "sight", "scope", "zoom"}, nil, 1.35},
	{.Fire_Empty, {"fire", "shoot", "shot", "attack", "dry", "dryfire"}, {"fireempty", "firelast", "shootempty", "shootlast", "dryfire", "lastshot", "emptyfire"}, {"empty", "last", "dry", "final"}, nil, 1.3},
	{.Fire, {"fire", "shoot", "shot", "attack", "firing", "recoil", "primary", "burst", "auto", "semi"}, nil, nil, {"reload", "select", "mode", "switch"}, 1},
	{.Empty_Reload, {"reload", "rld", "reloading"}, {"reloadempty", "emptyreload", "reloadlong", "reloaddry", "reloadfull"}, {"empty", "dry", "long", "full", "outofammo"}, nil, 1.3},
	{.Tactical_Reload, {"reload", "rld", "reloading"}, {"reloadtac", "tacreload", "reloadtactical", "tacticalreload", "reloadshort", "reloadpartial"}, {"tac", "tactical", "short", "partial", "fast", "speed"}, nil, 1.3},
	{.Reload, {"reload", "rld", "reloading", "magswap", "magchange"}, nil, nil, {"start", "end", "loop", "insert", "begin", "enter", "finish", "exit", "shell", "single"}, 1},
	{.Reload_Start, {"start", "begin", "enter", "open", "in", "intro"}, {"reloadstart", "startreload", "reloadbegin", "reloadenter", "reloadopen", "reloadintro", "idletoreload", "toreload"}, {"reload", "rld", "reloading", "load", "loading"}, {"fire", "shoot"}, 1.3},
	{.Reload_Insert, {"insert", "loop", "shell", "single", "load", "inserting", "step"}, {"reloadinsert", "reloadstep", "insertshell", "shellinsert", "reloadloop", "loadshell", "shellload", "reloadshell", "reloadsingle", "insertround", "loadround"}, {"reload", "rld", "reloading", "insert", "shell", "round", "load"}, {"start", "begin", "end", "finish", "exit", "fire", "shoot"}, 1.3},
	{.Reload_End, {"end", "finish", "exit", "close", "out", "outro", "stop"}, {"reloadend", "endreload", "reloadfinish", "reloadexit", "reloadclose", "reloadoutro", "reloadtoidle", "reloadto"}, {"reload", "rld", "reloading", "load", "loading"}, {"fire", "shoot"}, 1.3},
	{.Unjam, {"unjam", "clear", "clearjam", "fixjam", "malfunctionclear", "tapack", "remedy"}, {"unjam", "clearjam", "fixjam", "jamclear", "jamfix"}, nil, nil, 1.3},
	{.Jam, {"jam", "jammed", "malfunction", "misfire", "stovepipe"}, nil, nil, {"clear", "fix", "un"}, 1},
	{.Bolt, {"bolt", "rechamber", "chamber", "pump", "charge", "charging", "cock", "cocking", "rack", "cycle", "lever", "slide"}, nil, nil, {"reload", "fire", "shoot", "idle"}, 1},
	{.Draw, {"draw", "deploy", "equip", "pullout", "raise", "unholster", "takeout", "ready", "select", "pickup"}, {"firstdraw", "drawfirst", "pullout", "takeout"}, nil, {"reload"}, 1},
	{.Holster, {"holster", "putaway", "unequip", "lower", "stow", "putdown", "deselect", "hide"}, {"putaway", "putdown"}, nil, {"unholster"}, 1},
	{.Inspect, {"inspect", "lookat", "examine", "check", "fidget", "admire", "showoff", "look"}, {"lookat", "checkmag", "magcheck", "showoff"}, nil, nil, 1},
	{.Sprint, {"sprint", "run", "running", "dash"}, nil, nil, nil, 1},
	{.Walk, {"walk", "walking", "move", "moving", "jog", "strafe", "bob"}, nil, nil, nil, 1},
	{.Ads, {"ads", "aim", "aiming", "iron", "ironsight", "ironsights", "sight", "sights", "zoom", "scope", "adsin", "aimin"}, {"aimin", "adsin", "ironin", "zoomin", "sightin", "scopein", "aimenter", "adsenter", "aimstart", "adsstart"}, nil, {"out", "exit", "end", "lower", "leave", "stop", "release", "idle", "loop", "hold", "pose", "static", "aiming", "breathing", "breath", "fire", "shoot", "unaim", "unads"}, 1},
	{.Ads_Idle, {"idle", "loop", "hold", "pose", "static", "aiming", "breathing", "breath"}, {"aimidle", "adsidle", "aimloop", "adsloop", "ironidle", "zoomidle", "aimhold", "adshold", "aimingidle"}, {"ads", "aim", "aiming", "iron", "ironsight", "ironsights", "sight", "sights", "zoom", "scope"}, {"out", "exit", "end", "lower", "leave", "stop", "release", "fire", "shoot"}, 1.3},
	{.Ads_Out, {"out", "exit", "end", "lower", "leave", "stop", "release", "unaim", "unads", "adsout", "aimout"}, {"aimout", "adsout", "ironout", "zoomout", "sightout", "scopeout", "unaim", "unads", "aimexit", "adsexit", "aimend", "adsend"}, {"ads", "aim", "aiming", "iron", "ironsight", "ironsights", "sight", "sights", "zoom", "scope", "unaim", "unads", "adsout", "aimout"}, {"fire", "shoot"}, 1.3},
	{.Melee, {"melee", "bash", "stab", "slash", "swing", "hit", "knife", "punch", "butt", "strike", "attackmelee", "jab", "hook", "uppercut", "chop", "thrust"}, {"meleeattack"}, nil, {"heavy", "strong", "power", "charged", "secondary", "alt", "get", "react", "reaction", "damage", "hurt", "gethit", "hitreact"}, 1.1},
	{.Attack2, {"heavy", "strong", "power", "charged", "secondary", "alt", "attack2", "special"}, {"heavyattack", "attackheavy", "secondaryattack", "attacksecondary", "attack2", "altattack", "attackalt", "powerattack", "chargedattack", "strongattack", "heavyslash", "heavyswing"}, {"attack", "slash", "swing", "stab", "hit", "strike", "punch", "melee", "chop", "attack2"}, nil, 1.3},
	{.Block_Start, {"start", "begin", "enter", "in", "raise", "up"}, {"blockstart", "startblock", "blockin", "blockbegin", "parrystart", "guardstart", "guardup", "blockenter"}, {"block", "parry", "guard", "defend", "defense"}, nil, 1.3},
	{.Block, {"block", "parry", "guard", "defend", "defense", "blocking"}, {"blockloop", "blockidle", "blockhold", "parryloop", "guardloop", "guardidle"}, nil, {"start", "begin", "enter", "end", "stop", "exit", "out"}, 1},
	{.Block_End, {"end", "stop", "exit", "out", "lower", "down", "release"}, {"blockend", "blockstop", "endblock", "blockout", "blockexit", "parryend", "guardend", "guarddown"}, {"block", "parry", "guard", "defend", "defense"}, nil, 1.3},
	{.Use, {"use", "drink", "eat", "inject", "heal", "consume", "apply", "bandage", "smoke", "injection", "healing", "sip", "gulp", "swallow", "spray", "activate", "press", "toggle"}, {"useitem", "itemuse"}, nil, {"start", "begin", "enter", "loop", "hold", "end", "stop", "exit", "finish", "takeout", "out"}, 1},
	{.Use_Start, {"start", "begin", "enter", "in", "raise", "up", "open"}, {"usestart", "startuse", "drinkstart", "eatstart", "takestart", "healstart", "injectstart"}, {"use", "drink", "eat", "inject", "heal", "consume", "take", "apply", "bandage", "smoke"}, nil, 1.3},
	{.Use_Loop, {"loop", "hold", "idle", "holding", "continue"}, {"useloop", "drinkloop", "eatloop", "takeloop", "healloop", "usehold"}, {"use", "drink", "eat", "inject", "heal", "consume", "take", "apply", "bandage", "smoke"}, nil, 1.3},
	{.Use_End, {"end", "stop", "exit", "finish", "out", "lower", "down", "close"}, {"useend", "usestop", "drinkend", "eatend", "takestop", "takeend", "healend", "injectend"}, {"use", "drink", "eat", "inject", "heal", "consume", "take", "apply", "bandage", "smoke"}, nil, 1.3},
	{.Throw, {"throw", "toss", "lob", "pitch", "hurl"}, {"throwgrenade", "grenadethrow"}, nil, nil, 1.2},
	{.Idle, {"idle", "rest", "hold", "static", "pose", "bind", "stand", "base", "breathing", "breath", "breathe"}, {"breathing", "idleloop"}, nil, {"to", "fire", "reload"}, 0.9},
}

@(private = "file")
FIRST_PERSON_TOKENS := []string{"fp", "1p", "vm", "v", "view", "viewmodel", "arms", "firstperson", "fps"}
@(private = "file")
THIRD_PERSON_TOKENS := []string{"tp", "3p", "wm", "w", "world", "worldmodel", "thirdperson", "tps", "body", "player", "citizen"}

// Classifies one animation name, with motion to break ties and rescue
// meaningless names (AnimationClassifier.Classify).
classify_animation :: proc(name: string, motion: Maybe(Animation_Motion_Hint) = nil, allocator := context.allocator) -> Animation_Guess {
	tokens := split_tokens(name)
	joined := joined_tokens(tokens)
	perspective := Animation_Perspective.Any
	if has_token(tokens, ..THIRD_PERSON_TOKENS) {
		perspective = .Third_Person
	} else if has_token(tokens, ..FIRST_PERSON_TOKENS) {
		perspective = .First_Person
	}
	best := Animation_Role.Unknown
	best_score: f32
	reason := "no matching name"
	for rule in RULES {
		score: f32
		why: string
		matched_joined := ""
		for j in rule.joined {
			if strings.contains(joined, j) {
				matched_joined = j
				break
			}
		}
		if matched_joined != "" {
			score = 1
			why = fmt.tprintf("name contains '%s'", matched_joined)
		} else if has_token(tokens, ..rule.any) {
			if rule.requires != nil && !has_token(tokens, ..rule.requires) {
				continue
			}
			score = rule.requires == nil ? 0.8 : 0.95
			first := ""
			found: for t in tokens {
				for a in rule.any {
					if t == a || (len(a) >= 4 && strings.has_prefix(t, a)) {
						first = t
						break found
					}
				}
			}
			why = fmt.tprintf("'%s' in name", first)
		} else {
			continue
		}
		if rule.excludes != nil && has_token(tokens, ..rule.excludes) {
			score *= 0.45
		}
		if contains_token(tokens, rule.any[0]) {
			score += 0.02
		}
		score *= rule.weight
		if score > best_score {
			best_score = score
			best = rule.role
			reason = why
		}
	}
	if m, ok := motion.?; ok {
		role, conf, why := role_from_motion(m)
		if best == .Unknown && role != .Unknown {
			best = role
			best_score = conf
			reason = why
		} else if role == best && role != .Unknown {
			best_score = min(1, best_score + 0.1)
		}
	}
	return {strings.clone(name, allocator), best, min(1, best_score), strings.clone(reason, allocator), perspective}
}

@(private = "file")
role_from_motion :: proc(m: Animation_Motion_Hint) -> (Animation_Role, f32, string) {
	if m.magazine_travel > 2 && m.duration > 1 {
		return .Reload, 0.6, "magazine leaves the weapon"
	}
	if m.bolt_travel > 0.3 && m.duration < 0.6 {
		return .Fire, 0.55, "short clip with slide/bolt cycling"
	}
	if m.bolt_travel > 0.3 && m.duration >= 0.6 {
		return .Bolt, 0.5, "bolt cycles without magazine change"
	}
	if m.root_travel < 0.05 && m.duration > 0.5 && m.max_bone_motion < 0.1 {
		return .Idle, 0.5, "almost no motion"
	}
	return .Unknown, 0, "motion inconclusive"
}

@(private = "file")
digit_count :: proc(s: string) -> int {
	n := 0
	for c in s {
		if unicode.is_digit(c) {
			n += 1
		}
	}
	return n
}

// Each role to the clip with the highest confidence, preferring the asked
// perspective, then fewer digits, then shorter names (AnimationClassifier.Assign).
assign_animations :: proc(guesses: []Animation_Guess, prefer := Animation_Perspective.Any, allocator := context.allocator) -> map[Animation_Role]Animation_Guess {
	result := make(map[Animation_Role]Animation_Guess, 16, allocator)
	Ranked :: struct {
		g:     Animation_Guess,
		score: f32,
	}
	for role in Animation_Role {
		if role == .Unknown {
			continue
		}
		group := make([dynamic]Ranked, context.temp_allocator)
		for g in guesses {
			if g.role != role {
				continue
			}
			s := g.confidence
			if prefer != .Any && g.perspective == prefer {
				s += 0.15
			}
			if prefer != .Any && g.perspective != .Any && g.perspective != prefer {
				s -= 0.3
			}
			append(&group, Ranked{g, s})
		}
		if len(group) == 0 {
			continue
		}
		slice.stable_sort_by(group[:], proc(a, b: Ranked) -> bool {
			if a.score != b.score {
				return a.score > b.score
			}
			da, db := digit_count(a.g.animation), digit_count(b.g.animation)
			if da != db {
				return da < db
			}
			return len(a.g.animation) < len(b.g.animation)
		})
		result[role] = group[0].g
	}
	if !(.Reload in result) {
		if tac, ok := result[.Tactical_Reload]; ok {
			g := tac
			g.role = .Reload
			g.confidence = tac.confidence * 0.9
			g.reason = "tactical reload used as reload"
			result[.Reload] = g
		} else if empty, ok2 := result[.Empty_Reload]; ok2 {
			g := empty
			g.role = .Reload
			g.confidence = empty.confidence * 0.85
			g.reason = "empty reload used as reload"
			result[.Reload] = g
		}
	}
	if .Reload_Start in result && .Reload_End in result && !(.Reload_Insert in result) {
		if middle, ok := result[.Reload]; ok {
			g := middle
			g.role = .Reload_Insert
			g.reason = "reload between a reload start and end"
			result[.Reload_Insert] = g
			delete_key(&result, Animation_Role.Reload)
		}
	}
	if !(.Fire in result) {
		if ads, ok := result[.Ads_Fire]; ok {
			g := ads
			g.role = .Fire
			g.confidence = ads.confidence * 0.8
			g.reason = "ADS fire used as fire"
			result[.Fire] = g
		}
	}
	return result
}

// ---- weapon types ----

Weapon_Type :: enum u8 {
	Pistol,
	Revolver,
	Rifle,
	Smg,
	Shotgun,
	Sniper,
	Launcher,
	Melee,
	Throwable,
	Item,
	Unarmed,
	Custom,
}

weapon_type_name :: proc(t: Weapon_Type) -> string {
	switch t {
	case .Pistol: return "Pistol"
	case .Revolver: return "Revolver"
	case .Rifle: return "Rifle"
	case .Smg: return "Smg"
	case .Shotgun: return "Shotgun"
	case .Sniper: return "Sniper"
	case .Launcher: return "Launcher"
	case .Melee: return "Melee"
	case .Throwable: return "Throwable"
	case .Item: return "Item"
	case .Unarmed: return "Unarmed"
	case .Custom: return "Custom"
	}
	return "Custom"
}

weapon_type_label :: proc(t: Weapon_Type) -> string {
	#partial switch t {
	case .Smg: return "SMG"
	case .Sniper: return "Sniper Rifle"
	case .Unarmed: return "Fists"
	}
	return weapon_type_name(t)
}

weapon_type_from_key :: proc(key: string) -> (Weapon_Type, bool) {
	for t in Weapon_Type {
		if strings.equal_fold(weapon_type_name(t), key) || strings.equal_fold(weapon_type_label(t), key) {
			return t, true
		}
	}
	if strings.equal_fold(key, "fists") {
		return .Unarmed, true
	}
	return .Custom, false
}

is_firearm :: proc(t: Weapon_Type) -> bool {
	return !(t == .Melee || t == .Throwable || t == .Item || t == .Unarmed)
}

type_two_handed :: proc(t: Weapon_Type) -> bool {
	#partial switch t {
	case .Rifle, .Smg, .Shotgun, .Sniper, .Launcher, .Pistol, .Revolver:
		return true
	}
	return false
}

// The citizen/human animgraph holdtype.
type_hold_type :: proc(t: Weapon_Type) -> int {
	switch t {
	case .Pistol, .Revolver: return 1
	case .Rifle, .Smg, .Sniper: return 2
	case .Shotgun: return 3
	case .Melee: return 6
	case .Launcher: return 7
	case .Item, .Throwable: return 4
	case .Unarmed: return 5
	case .Custom: return 2
	}
	return 2
}

type_typical_length :: proc(t: Weapon_Type) -> (lo, hi: f32) {
	switch t {
	case .Pistol: return 5, 13
	case .Revolver: return 7, 16
	case .Smg: return 12, 30
	case .Rifle: return 26, 44
	case .Shotgun: return 26, 50
	case .Sniper: return 36, 60
	// Shoulder launchers run 30 to 65 in (an RPG-7 tube 37 in, a
	// Panzerschreck 65 in); a 92 in one is a unit mix-up (the CC0 RPG7).
	case .Launcher: return 28, 56
	case .Melee: return 3, 72
	case .Throwable: return 2.5, 16
	case .Item: return 1, 48
	case .Unarmed: return 0, 200
	case .Custom: return 4, 80
	}
	return 4, 80
}

Part_Kind :: enum u8 {
	Magazine,
	Slide,
	Bolt,
	Charging_Handle,
	Trigger,
	Hammer,
	Cylinder,
	Pump,
	Foregrip,
	Stock,
	Scope,
	Barrel,
}

part_kind_name :: proc(k: Part_Kind) -> string {
	switch k {
	case .Magazine: return "Magazine"
	case .Slide: return "Slide"
	case .Bolt: return "Bolt"
	case .Charging_Handle: return "ChargingHandle"
	case .Trigger: return "Trigger"
	case .Hammer: return "Hammer"
	case .Cylinder: return "Cylinder"
	case .Pump: return "Pump"
	case .Foregrip: return "Foregrip"
	case .Stock: return "Stock"
	case .Scope: return "Scope"
	case .Barrel: return "Barrel"
	}
	return ""
}

type_expected_parts :: proc(t: Weapon_Type) -> []Part_Kind {
	@(static) pistol := [?]Part_Kind{.Magazine, .Slide, .Trigger}
	@(static) revolver := [?]Part_Kind{.Cylinder, .Hammer, .Trigger}
	@(static) rifle := [?]Part_Kind{.Magazine, .Bolt, .Trigger}
	@(static) shotgun := [?]Part_Kind{.Pump, .Trigger}
	@(static) launcher := [?]Part_Kind{.Trigger}
	#partial switch t {
	case .Pistol: return pistol[:]
	case .Revolver: return revolver[:]
	case .Rifle, .Smg, .Sniper: return rifle[:]
	case .Shotgun: return shotgun[:]
	case .Launcher: return launcher[:]
	}
	return nil
}

@(private = "file")
Name_Hint :: struct {
	type:  Weapon_Type,
	names: []string,
}

@(private = "file")
NAME_HINTS := []Name_Hint {
	{.Revolver, {"revolver", "magnum", "python", "colt", "44", "357", "cylinder", "peacemaker", "rhino"}},
	{.Pistol, {"pistol", "handgun", "glock", "deagle", "deserteagle", "eagle", "beretta", "m9", "m1911", "1911", "usp", "p250", "p2000", "fiveseven", "sidearm", "sig", "makarov", "tec9", "cz75"}},
	{.Smg, {"smg", "uzi", "mp5", "mp7", "mp9", "p90", "vector", "ump", "mac10", "mac", "thompson", "bizon", "submachine", "pdw", "mp40", "ppsh"}},
	{.Shotgun, {"shotgun", "spas", "benelli", "m870", "remington", "nova", "xm1014", "sawedoff", "sawnoff", "sawnoffs", "sawedoffs", "coachgun", "pump", "doublebarrel", "aa12", "saiga"}},
	{.Sniper, {"sniper", "awp", "awm", "barrett", "m82", "l96", "scout", "ssg", "m24", "dragunov", "svd", "kar98", "mosin", "boltaction", "marksman", "dmr", "rifle_sniper"}},
	{.Launcher, {"rpg", "launcher", "bazooka", "rocket", "grenadelauncher", "m79", "at4", "javelin", "stinger", "law", "panzerfaust"}},
	{.Melee, {"knife", "sword", "katana", "axe", "hatchet", "bat", "crowbar", "machete", "blade", "melee", "club", "wrench", "dagger", "bayonet", "spear", "mace", "pipe", "balisong", "butterfly", "mariposa", "karambit", "cleaver", "sickle", "scythe", "hammer", "baton", "nightstick", "shovel", "pickaxe", "halberd", "rapier", "saber", "sabre", "scimitar", "tomahawk"}},
	{.Throwable, {"grenade", "handgrenade", "molotov", "cocktail", "flashbang", "frag", "throwable", "throwing", "dynamite", "firebomb", "shuriken", "kunai"}},
	{.Item, {"flashlight", "torch", "lamp", "lantern", "bottle", "flask", "syringe", "injector", "medkit", "bandage", "pills", "phone", "cellphone", "smartphone", "radio", "walkie", "camera", "can", "soda", "beer", "food", "burger", "apple", "key", "keycard", "lighter", "map", "book", "compass", "binocular", "binoculars", "tablet", "detector", "flare", "item", "consumable", "potion", "drink"}},
	{.Unarmed, {"fist", "fists", "unarmed", "punch", "boxing", "barehand", "barehands"}},
	{.Rifle, {"rifle", "ak", "ak47", "ak74", "akm", "m4", "m4a1", "m16", "ar15", "ar", "scar", "famas", "aug", "g36", "galil", "hk416", "assault", "carbine", "fal", "m14"}},
}

// The weapon types a name speaks for (WeaponClassifier.NamedTypes).
named_types :: proc(text: string) -> []Weapon_Type {
	tokens := split_tokens(text)
	joined := joined_tokens(tokens)
	Hit :: struct {
		type:  Weapon_Type,
		alias: string,
		token: string,
	}
	hits := make([dynamic]Hit, context.temp_allocator)
	for h in NAME_HINTS {
		for n in h.names {
			for t in tokens {
				if t == n || (len(n) >= 5 && (strings.has_prefix(t, n) || strings.contains(joined, n))) {
					append(&hits, Hit{h.type, n, t})
					break
				}
			}
		}
	}
	out := make([dynamic]Weapon_Type, context.temp_allocator)
	for h in hits {
		dropped := false
		for o in hits {
			if o.type != h.type && o.token == h.token && strings.has_prefix(o.token, o.alias) && !strings.has_prefix(h.token, h.alias) {
				dropped = true
				break
			}
		}
		if dropped {
			continue
		}
		for o in hits {
			if o.type != h.type && len(o.alias) > len(h.alias) && strings.contains(o.alias, h.alias) {
				dropped = true
				break
			}
		}
		if !dropped && !slice.contains(out[:], h.type) {
			append(&out, h.type)
		}
	}
	return out[:]
}

names_a_type :: proc(text: string) -> bool {
	return len(named_types(text)) > 0
}
