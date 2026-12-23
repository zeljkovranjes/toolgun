package weapon

import "core:slice"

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
}

SOUND_ACTIONS := [Sound_Action]string {
	.Fire         = "fire",
	.Swing        = "swing",
	.Reload       = "reload",
	.Magazine_Out = "magazine out",
	.Magazine_In  = "magazine in",
	.Bolt         = "bolt",
	.Round_In     = "loading a round",
	.Dry          = "empty click",
}

// The action a sound's name says, for a gun or a melee weapon; reason says
// why a sound has none that the test plays.
sound_action :: proc(name: string, gun: bool) -> (action: Sound_Action, reason: string, ok: bool) {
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
	case has(words, joined, "impact", "hit", "ricochet", "hitwall", "hitflesh"):
		return {}, "it is something being hit, not the weapon", false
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
	return {}, "its name says no fire or reload", false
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

// When in a reload, from 0 to 1, each of its parts is heard.
sound_moment :: proc(action: Sound_Action) -> f32 {
	#partial switch action {
	case .Magazine_Out: return 0.27
	case .Magazine_In: return 0.77
	case .Bolt: return 0.9
	}
	return 0
}
