package usecases

import "core:fmt"
import "core:path/filepath"
import "core:slice"
import "core:strings"

import weapon "../domain/weapon"

// A weapon's own sound file and the action it plays with.
Weapon_Sound :: struct {
	path:   string,
	action: weapon.Sound_Action,
}

// One left out, and why.
Weapon_Sound_Skipped :: struct {
	path:   string,
	reason: string,
}

Weapon_Sounds :: struct {
	sounds:  []Weapon_Sound,
	skipped: []Weapon_Sound_Skipped,
}

// Read by the window's test.
@(private = "file")
PLAYED := []string{".wav", ".mp3", ".ogg", ".flac"}
// Sounds all the same, and what keeps them out.
@(private = "file")
UNPLAYED := [][2]string {
	{".vsnd_c", "it is compiled for the engine; its WAV, MP3 or OGG is not beside it"},
	{".aif", "AIFF is not read here"},
	{".aiff", "AIFF is not read here"},
	{".m4a", "M4A is not read here"},
	{".aac", "AAC is not read here"},
	{".wma", "WMA is not read here"},
	{".opus", "Opus is not read here"},
}

@(private = "file")
MODELS := []string{".fbx", ".glb", ".gltf", ".vmdl"}

@(private = "file")
SOUND_FILES_MAX :: 200

// The sounds that come with a weapon file: in its folder and two below, and
// in a sounds folder beside its folder (weapon/models beside weapon/sounds).
// Where other weapons share the folder, only those named after this one.
weapon_sounds :: proc(s: Services, path: string, type: weapon.Weapon_Type, allocator := context.allocator) -> (out: Weapon_Sounds) {
	context.allocator = allocator
	files := make([dynamic]string, context.temp_allocator)
	models := 0
	collect :: proc(s: Services, folder: string, depth: int, files: ^[dynamic]string, models: ^int) {
		entries, ok := s.files.list_directory(folder, context.temp_allocator)
		if !ok {
			return
		}
		slice.sort_by(entries, proc(a, b: Entry) -> bool {return a.name < b.name})
		for e in entries {
			if len(files) >= SOUND_FILES_MAX {
				return
			}
			full := join({folder, e.name}, context.temp_allocator)
			extension := strings.to_lower(filepath.ext(e.name), context.temp_allocator)
			switch {
			case e.kind == .Directory && depth > 0:
				collect(s, full, depth - 1, files, models)
			case e.kind != .File:
			case slice.contains(PLAYED, extension):
				append(files, full)
			case slice.contains(MODELS, extension) && !animation_only(e.name):
				models^ += 1
			case:
				for u in UNPLAYED {
					if u[0] == extension {
						append(files, full)
					}
				}
			}
		}
	}
	folder := filepath.dir(path)
	collect(s, folder, 2, &files, &models)
	parent := filepath.dir(folder)
	if entries, ok := s.files.list_directory(parent, context.temp_allocator); ok && parent != folder {
		for e in entries {
			if e.kind == .Directory && sound_folder(e.name) {
				collect(s, join({parent, e.name}, context.temp_allocator), 1, &files, &models)
			}
		}
	}
	stem := strings.to_lower(filepath.stem(path), context.temp_allocator)
	sounds := make([dynamic]Weapon_Sound)
	skipped := make([dynamic]Weapon_Sound_Skipped)
	next: for file, i in files {
		for other in files[:i] {
			if other == file {
				continue next
			}
		}
		if models > 1 && !strings.contains(strings.to_lower(file[min(len(parent), len(file)):], context.temp_allocator), stem) {
			// Another weapon's, or no telling whose.
			continue
		}
		extension := strings.to_lower(filepath.ext(file), context.temp_allocator)
		for u in UNPLAYED {
			if u[0] == extension {
				// Compiled from a file beside it, which is played.
				source := strings.trim_suffix(filepath.stem(file), ".vsnd")
				beside := false
				for other in files {
					beside ||= other != file && filepath.stem(other) == source
				}
				if !beside {
					append(&skipped, Weapon_Sound_Skipped{strings.clone(file), u[1]})
				}
				continue next
			}
		}
		// The weapon's own name says nothing about the sound ("firestar").
		name := strings.to_lower(filepath.stem(file), context.temp_allocator)
		if rest, _ := strings.remove(name, stem, 1, context.temp_allocator); strings.trim(rest, "_- .0123456789") != "" {
			name = rest
		}
		action, reason, ok := weapon.sound_action(name, weapon.is_firearm(type))
		if ok {
			append(&sounds, Weapon_Sound{strings.clone(file), action})
		} else {
			append(&skipped, Weapon_Sound_Skipped{strings.clone(file), reason})
		}
	}
	out = {sounds[:], skipped[:]}
	return
}

@(private = "file")
animation_only :: proc(name: string) -> bool {
	lower := strings.to_lower(name, context.temp_allocator)
	return strings.contains(lower, "@") || strings.contains(lower, "anim")
}

@(private = "file")
sound_folder :: proc(name: string) -> bool {
	lower := strings.to_lower(name, context.temp_allocator)
	for word in ([]string{"sound", "audio", "sfx"}) {
		if strings.contains(lower, word) {
			return true
		}
	}
	return false
}

// "Plays 2 of the weapon's own sounds: fire, reload"; "" for a weapon with
// no sound files at all.
weapon_sounds_text :: proc(sounds: ^Weapon_Sounds) -> string {
	if len(sounds.sounds) == 0 {
		return len(sounds.skipped) == 0 ? "" : "None of the weapon's sound files can be played for an action."
	}
	actions := make([dynamic]string, context.temp_allocator)
	for name, action in weapon.SOUND_ACTIONS {
		count := 0
		for sound in sounds.sounds {
			count += sound.action == action ? 1 : 0
		}
		if count > 0 {
			append(&actions, count > 1 ? fmt.tprintf("%s (%d)", name, count) : name)
		}
	}
	return fmt.tprintf("The weapon's own sounds: %s.", strings.join(actions[:], ", ", context.temp_allocator))
}
