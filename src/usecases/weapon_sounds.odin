package usecases

import "core:fmt"
import "core:path/filepath"
import "core:slice"
import "core:strings"

import weapon "../domain/weapon"
import "../jsondoc"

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
		action, reason, ok := weapon.sound_action(name, type)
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
	for info, action in weapon.SOUND_ACTIONS {
		name := strings.to_lower(info.label, context.temp_allocator)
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

// What is heard for each action: the files chosen for it by hand, else the
// weapon's own.
weapon_sounds_chosen :: proc(s: Services, path: string, setup: ^weapon.Weapon_Setup, allocator := context.allocator) -> Weapon_Sounds {
	context.allocator = allocator
	found := weapon_sounds(s, path, setup.type)
	sounds := make([dynamic]Weapon_Sound)
	skipped := make([dynamic]Weapon_Sound_Skipped)
	for sound in found.sounds {
		if setup.sounds[sound.action].use == .Auto {
			append(&sounds, sound)
		}
	}
	for choice, action in setup.sounds {
		if choice.use != .Files || !weapon.sound_applies(setup.type, action) {
			continue
		}
		for file in choice.files {
			if s.files.kind(file) == .File {
				append(&sounds, Weapon_Sound{strings.clone(file), action})
			} else {
				append(&skipped, Weapon_Sound_Skipped{strings.clone(file), "it is not there any more"})
			}
		}
	}
	append(&skipped, ..found.skipped)
	return {sounds[:], skipped[:]}
}

// A sound event of files in the weapon's folder, one of them at random each
// time, written beside them as stem.sound.
@(private)
sound_event_put :: proc(b: ^Bake, stem: string, files: []string, volume, distance: f32) -> string {
	heard := make([]string, len(files), context.temp_allocator)
	for file, i in files {
		heard[i] = strings.concatenate({file[:len(file) - len(filepath.ext(file))], ".vsnd"}, context.temp_allocator)
	}
	path := strings.concatenate({stem, ".sound"})
	put_text(b, path, sound_event_text(heard, volume, distance))
	return path
}

// An s&box sound event that plays one of these compiled sounds (.vsnd).
@(private)
sound_event_text :: proc(files: []string, volume, distance: f32) -> string {
	event := make(jsondoc.Object)
	jsondoc.set(&event, "UI", false)
	jsondoc.set(&event, "Volume", num(volume))
	jsondoc.set(&event, "Pitch", string("1"))
	jsondoc.set(&event, "Decibels", jsondoc.Number("70"))
	jsondoc.set(&event, "SelectionMode", string("Random"))
	sounds := make(jsondoc.Array)
	for file in files {
		append(&sounds, file)
	}
	jsondoc.set(&event, "Sounds", sounds)
	jsondoc.set(&event, "Occlusion", true)
	jsondoc.set(&event, "AirAbsorption", true)
	jsondoc.set(&event, "Transmission", true)
	jsondoc.set(&event, "DistanceAttenuation", true)
	jsondoc.set(&event, "Distance", jsondoc.Number(num(distance)))
	jsondoc.set(&event, "__references", make(jsondoc.Array))
	jsondoc.set(&event, "__version", jsondoc.Number("1"))
	return jsondoc.to_string(event)
}

// Copies the sounds of each action into the weapon's folder, with the sound
// events its component plays. Returns the events' paths, "" for none.
@(private)
weapon_sounds_bake :: proc(b: ^Bake) -> (events: [weapon.Sound_Action]string) {
	heard := weapon_sounds_chosen(b.s, b.session.path, &b.session.setup)
	files: [weapon.Sound_Action][dynamic]string
	for sound in heard.sounds {
		if !weapon.sound_applies(b.session.setup.type, sound.action) {
			continue
		}
		data, ok := b.s.files.read_file(sound.path, context.allocator)
		if !ok || len(data) == 0 {
			append(&b.result.notes, fmt.aprintf("%s could not be read and is not heard.", sound.path))
			continue
		}
		list := &files[sound.action]
		key, _ := strings.replace_all(weapon.SOUND_ACTIONS[sound.action].key, "-", "_", context.temp_allocator)
		file := fmt.aprintf("%s/sounds/%s_%s_%d%s", b.folder, b.name, key, len(list) + 1, strings.to_lower(filepath.ext(sound.path), context.temp_allocator))
		put_bytes(b, file, data)
		append(list, file)
	}
	names := make([dynamic]string, context.temp_allocator)
	for list, action in files {
		if len(list) == 0 {
			continue
		}
		info := weapon.SOUND_ACTIONS[action]
		key, _ := strings.replace_all(info.key, "-", "_", context.temp_allocator)
		events[action] = sound_event_put(b, fmt.aprintf("%s/sounds/%s_%s", b.folder, b.name, key), list[:], info.volume, info.distance)
		append(&names, strings.to_lower(info.label, context.temp_allocator))
	}
	if len(names) > 0 {
		append(&b.result.notes, fmt.aprintf("Sounds: %s.", strings.join(names[:], ", ", context.temp_allocator)))
	}
	return
}
