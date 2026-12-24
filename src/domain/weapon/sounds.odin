package weapon

import "core:fmt"
import "core:slice"
import "core:strings"

// Which action a weapon's own sound file belongs to, by its name.
Sound_Action :: enum u8 {
	Fire,
	Swing,
	// A whole reload in one sound, or its parts.
	Reload,
	Magazine_Out,
	Magazine_In,
	Bolt,
	// A round loaded by hand.
	Round_In,
	Dry,
	Draw,
	// A throwable's: readied, thrown, off a wall, and going off.
	Pin,
	Throw,
	Bounce,
	Blast,
}

Sound_Info :: struct {
	key, label: string,
	// How loud it is in the game and how far off it is heard (inches).
	volume, distance: f32,
}

SOUND_ACTIONS := [Sound_Action]Sound_Info {
	.Fire         = {"fire", "Shot", 1, 4096},
	.Swing        = {"swing", "Swing", 0.8, 1000},
	.Reload       = {"reload", "Reload", 0.7, 800},
	.Magazine_Out = {"mag-out", "Magazine out", 0.7, 800},
	.Magazine_In  = {"mag-in", "Magazine in", 0.7, 800},
	.Bolt         = {"bolt", "Bolt", 0.7, 800},
	.Round_In     = {"round", "Loading a round", 0.7, 800},
	.Dry          = {"dry", "Empty click", 0.6, 600},
	.Draw         = {"draw", "Draw", 0.6, 600},
	.Pin          = {"pin", "Pin", 0.6, 600},
	.Throw        = {"throw", "Throw", 0.8, 1000},
	.Bounce       = {"bounce", "Bounce", 0.7, 1200},
	.Blast        = {"blast", "Going off", 1, 6000},
}

sound_applies :: proc(t: Weapon_Type, action: Sound_Action) -> bool {
	switch action {
	case .Fire, .Reload, .Magazine_Out, .Magazine_In, .Bolt, .Round_In, .Dry: return is_firearm(t)
	case .Swing: return t == .Melee || t == .Unarmed
	case .Pin, .Throw, .Bounce, .Blast: return t == .Throwable
	case .Draw: return stats_apply(t)
	}
	return false
}

// What is heard for an action: the weapon's own files, matched by name,
// files chosen by hand that take turns, or nothing.
Sound_Choice :: struct {
	use:   Character_Files,
	files: [dynamic]string,
}

sound_action_from_key :: proc(key: string) -> (Sound_Action, bool) {
	for info, action in SOUND_ACTIONS {
		if strings.equal_fold(info.key, key) {
			return action, true
		}
	}
	return .Fire, false
}

// "fire=a.wav,b.wav;dry=off;reload=auto", or auto or off for every action. A
// path with a comma or semicolon in it stands in double quotes.
sounds_parse :: proc(text: string, allocator := context.allocator) -> (out: [Sound_Action]Maybe(Sound_Choice), error: string) {
	for use in ([2]Character_Files{.Auto, .Off}) {
		if strings.equal_fold(strings.trim_space(text), use == .Auto ? "auto" : "off") {
			for &choice in out {
				choice = Sound_Choice{use = use}
			}
			return
		}
	}
	for piece in split_quoted(text, ';') {
		one := strings.trim_space(piece)
		if one == "" {
			continue
		}
		key, equals, given := strings.partition(one, "=")
		key, given = strings.trim_space(key), strings.trim_space(given)
		action, known := sound_action_from_key(key)
		if equals == "" || !known || given == "" {
			names := make([dynamic]string, context.temp_allocator)
			for info in SOUND_ACTIONS {
				append(&names, info.key)
			}
			return {}, fmt.tprintf("'%s' is not an action and its sound, such as fire=shot.wav (%s)", one, strings.join(names[:], ", ", context.temp_allocator))
		}
		choice: Sound_Choice
		switch strings.to_lower(given, context.temp_allocator) {
		case "auto":
		case "off":
			choice.use = .Off
		case:
			choice = {use = .Files, files = make([dynamic]string, allocator)}
			for file in split_quoted(given, ',') {
				path := strings.trim(strings.trim_space(file), "\"")
				if !attach_sound_fits(path) {
					return {}, fmt.tprintf("'%s' is not a sound file (WAV, MP3, OGG or FLAC)", path)
				}
				append(&choice.files, strings.clone(path, allocator))
			}
		}
		out[action] = choice
	}
	return
}

// The action a sound's name says, for a weapon of a type; reason says why a
// sound has none.
sound_action :: proc(name: string, t: Weapon_Type) -> (action: Sound_Action, reason: string, ok: bool) {
	gun := is_firearm(t)
	words := split_tokens(name)
	joined := joined_tokens(words)
	has :: proc(words: []string, joined: string, list: ..string) -> bool {
		for w in list {
			if slice.contains(words, w) || joined == w {
				return true
			}
		}
		// "gunshot", "magout": one word made of two.
		for w in words {
			for l in list {
				if len(l) >= 5 && len(w) > len(l) && contains_word(w, l) {
					return true
				}
			}
		}
		return false
	}
	drawn :: proc(words: []string, joined: string, has: proc(words: []string, joined: string, list: ..string) -> bool) -> bool {
		return has(words, joined, "unholster") || has(words, joined, "draw", "deploy", "equip", "takeout") && !has(words, joined, "unequip", "undeploy")
	}
	pair :: proc(words: []string, first, second: []string) -> bool {
		a, b := false, false
		for w in words {
			a ||= slice.contains(first, w)
			b ||= slice.contains(second, w)
			for f in first {
				for s in second {
					if len(w) == len(f) + len(s) && w[:len(f)] == f && w[len(f):] == s {
						return true
					}
				}
			}
		}
		return a && b
	}
	switch {
	case has(words, joined, "distant", "distance", "far", "tail", "echo", "reverb"):
		return {}, "it is the shot heard from far away", false
	case has(words, joined, "silenced", "suppressed", "silencer", "suppressor"):
		return {}, "it is for a silencer the weapon is not wearing", false
	case has(words, joined, "loop", "looping"):
		return {}, "it is a loop, and each shot here is played on its own", false
	case t == .Throwable:
		switch {
		case has(words, joined, "explode", "explosion", "boom", "blast", "detonate", "detonation", "shatter", "smash", "ignite", "burst"):
			return .Blast, "", true
		case has(words, joined, "bounce", "impact", "hit", "land", "stick"):
			return .Bounce, "", true
		case has(words, joined, "pin", "pinpull", "pullpin", "lever", "prime", "light", "cook"):
			return .Pin, "", true
		case has(words, joined, "throw", "toss", "swing", "whoosh", "woosh", "swoosh", "launch"):
			return .Throw, "", true
		case drawn(words, joined, has):
			return .Draw, "", true
		}
		return {}, "its name says nothing a throwable does", false
	case has(words, joined, "impact", "hit", "ricochet", "hitwall", "hitflesh"):
		return {}, "it is something being hit, not the weapon", false
	case drawn(words, joined, has):
		return .Draw, "", true
	}
	if !gun {
		if has(words, joined, "swing", "swoosh", "whoosh", "woosh", "slash", "stab", "attack", "miss", "swipe", "melee") {
			return .Swing, "", true
		}
		return {}, "its name says no swing", false
	}
	mag := []string{"mag", "magazine", "clip"}
	switch {
	case has(words, joined, "dry", "empty", "dryfire", "click") && !has(words, joined, "reload"):
		return .Dry, "", true
	case pair(words, mag, {"out", "remove", "eject", "detach", "release"}):
		return .Magazine_Out, "", true
	case pair(words, mag, {"in", "insert", "attach", "load"}):
		return .Magazine_In, "", true
	case has(words, joined, "shell", "insert", "round") && !has(words, joined, "casing", "drop", "eject", "bounce"):
		return .Round_In, "", true
	case has(words, joined, "bolt", "boltpull", "slide", "slideback", "slideforward", "cock", "cocking", "charge", "charging", "pump", "rack", "chamber"):
		return .Bolt, "", true
	case has(words, joined, "reload", "reloading"):
		return .Reload, "", true
	case has(words, joined, "fire", "firing", "shoot", "shot", "gunshot", "gunfire", "shooting", "blast", "attack", "single", "launch"):
		return .Fire, "", true
	}
	return {}, "its name says no shot, reload or draw", false
}

@(private = "file")
contains_word :: proc(s, part: string) -> bool {
	for i in 0 ..= len(s) - len(part) {
		if s[i:i + len(part)] == part {
			return true
		}
	}
	return false
}

// The parts of a reload heard on their own, by the event of its clip that
// each one is at.
RELOAD_SOUNDS := [3]struct {
	action: Sound_Action,
	event:  Weapon_Event_Kind,
	usual:  f32,
}{{.Magazine_Out, .MagazineDetach, 0.27}, {.Magazine_In, .MagazineInsert, 0.77}, {.Bolt, .BoltPull, 0.9}}

// When in a reload, from 0 to 1, each of its parts is heard: where its clip
// moves that part, else where reloads usually do.
sound_moments :: proc(events: []Weapon_Event) -> (out: [Sound_Action]f32) {
	for part in RELOAD_SOUNDS {
		out[part.action] = part.usual
		find: for role in ([3]Animation_Role{.Reload, .Empty_Reload, .Tactical_Reload}) {
			for e in events {
				if e.role == role && e.kind == part.event {
					out[part.action] = e.time
					break find
				}
			}
		}
	}
	return
}
