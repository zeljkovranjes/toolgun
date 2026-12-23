package weapon

import "core:slice"
import "core:strings"

// Which of a character's clips are for a weapon, and what each plays. Its
// own files name an action each; a pack's hold every weapon's and every
// move's, of which only the weapon's own fit it.

Character_Clip :: struct {
	name:   string,
	// What the character does with the weapon in it.
	role:   Animation_Role,
	// Why it plays nothing; "" for one that plays.
	reason: string,
	// How well its name fits the weapon: named for it, for its type, or
	// for none.
	fit:    int,
}

// The clips by name; two_hands is how the weapon is held. The reasons are
// constants. files is the file each is from; weapon_name is the weapon's.
match_character_clips :: proc(names, files: []string, type: Weapon_Type, two_hands: bool, weapon_name: string, allocator := context.allocator) -> []Character_Clip {
	out := make([]Character_Clip, len(names), allocator)
	best: [Animation_Role]int
	for name, i in names {
		out[i] = character_clip(name, type, two_hands, weapon_name)
	}
	for &clip, i in out {
		// A pack for many weapons idles with empty hands in the idle it
		// names none of them in.
		if clip.reason == "" && clip.role == .Idle && clip.fit <= 0 {
			for other, k in out {
				if files[k] == files[i] && other.reason == OTHER_KIND {
					clip.reason = "a pack's idle without a weapon"
					break
				}
			}
		}
		if out[i].reason == "" {
			best[out[i].role] = max(best[out[i].role], out[i].fit)
		}
	}
	// One idle holds the weapon: the plainest named.
	idle := -1
	for clip, i in out {
		if clip.reason == "" && clip.role == .Idle && clip.fit == best[.Idle] && (idle < 0 || len(clip.name) < len(out[idle].name)) {
			idle = i
		}
	}
	best_attack := false
	for clip in out {
		best_attack |= clip.reason == "" && clip.role == .Fire
	}
	for &clip, i in out {
		if clip.reason != "" {
			continue
		}
		if clip.fit < best[clip.role] {
			clip.reason = "another is named for this weapon"
		} else if clip.role == .Idle && i != idle {
			clip.reason = "one idle plays, and another is it"
		} else if best_attack && (clip.role == .Throw || clip.role == .Use) {
			clip.reason = "the attack plays in its place"
		}
	}
	return out
}

@(private = "file")
OTHER_KIND :: "for another kind of weapon"

@(private = "file")
character_clip :: proc(name: string, type: Weapon_Type, two_hands: bool, weapon_name: string) -> (clip: Character_Clip) {
	clip.name = name
	tokens := split_tokens(name)
	gun := is_firearm(type)
	any :: proc(tokens: []string, words: ..string) -> bool {
		return has_token(tokens, ..words)
	}
	guess := classify_animation(name, nil, context.temp_allocator)
	if guess.perspective == .First_Person {
		clip.reason = "a first-person clip by its name"
		return
	}
	if any(tokens, "crouch", "crouching", "crouched", "prone", "crawl", "sit", "sitting", "swim", "swimming", "climb", "ladder", "driving", "jump", "jumping", "lie", "lying", "floor") {
		clip.reason = "for a character that is not standing"
		return
	}
	if any(tokens, "death", "die", "dying", "dead", "hurt", "react", "reaction", "knockdown", "stagger") || any(tokens, "hit", "damage") && !any(tokens, "attack", "swing", "slash", "stab", "melee") {
		clip.reason = "the character is hurt in it"
		return
	}
	joined := joined_tokens(tokens)
	if strings.contains(joined, "tpose") || strings.contains(joined, "apose") || strings.contains(joined, "bindpose") {
		clip.reason = "a rig's rest, not an animation"
		return
	}
	one := strings.contains(joined, "1h") || strings.contains(joined, "onehand")
	two := strings.contains(joined, "2h") || strings.contains(joined, "twohand")
	if one != two && two != two_hands {
		clip.reason = "for a weapon held with the other number of hands"
		return
	}
	if any(tokens, "dual", "dualwield", "akimbo") {
		clip.reason = "for a weapon in each hand"
		return
	}
	named := named_types(name)
	if len(named) > 0 && !slice.contains(named, type) {
		same := false
		for t in named {
			same |= gun && is_firearm(t)
		}
		if !same {
			clip.reason = OTHER_KIND
			return
		}
		clip.fit = -1
	} else if len(named) > 0 {
		clip.fit = 1
	}
	if any(tokens, "spell", "spellcast", "spellcasting", "bow") || !gun && any(tokens, "ranged", "shoot", "shooting") {
		clip.reason = OTHER_KIND
		return
	}
	for word in split_tokens(weapon_name) {
		if len(word) >= 3 && slice.contains(tokens, word) {
			clip.fit = 2
		}
	}
	// "Melee_Weapon_Idle" says what is held, then what is done.
	if !gun && guess.role == .Melee {
		plain := make([dynamic]string, context.temp_allocator)
		for t in tokens {
			if t != "melee" && t != "weapon" && t != "weapons" && len(named_types(t)) == 0 {
				append(&plain, t)
			}
		}
		if other := classify_animation(strings.join(plain[:], "_", context.temp_allocator), nil, context.temp_allocator); other.role != .Unknown {
			guess = other
		} else if !any(tokens, "bash", "stab", "slash", "swing", "punch", "strike", "jab", "hook", "chop", "thrust", "attack") {
			guess.role = .Unknown
		}
	}
	#partial switch guess.role {
	case .Unknown:
		clip.reason = "its name says no action (idle, attack, reload, draw, throw or use)"
	case .Melee, .Attack2:
		if gun {
			clip.reason = "a strike, which a gun's character does not play"
		} else {
			// Every swing takes its turn on an attack.
			clip.role = .Fire
		}
	case .Throw, .Use:
		if gun {
			clip.reason = "the weapon starts no such action on its character"
		} else {
			clip.role = guess.role
		}
	case .Idle, .Fire, .Draw:
		clip.role = guess.role
	case .Reload, .Tactical_Reload, .Empty_Reload:
		if gun {
			clip.role = guess.role
		} else {
			clip.reason = OTHER_KIND
		}
	case:
		clip.reason = "the weapon starts no such action on its character"
	}
	return
}

// What a clip's role is called on the character of a weapon of the type.
character_role_label :: proc(role: Animation_Role, type: Weapon_Type) -> string {
	if role == .Fire && !is_firearm(type) {
		return "attack"
	}
	return strings.to_lower(role_label(role), context.temp_allocator)
}
