package main

import "core:path/filepath"
import "core:slice"

import ma "vendor:miniaudio"
import sdl "vendor:sdl3"

import weapon "../domain/weapon"
import "../usecases"

// A weapon's sounds for the Sounds page and the Test view: read by miniaudio (WAV, MP3, OGG
// and FLAC) on the job that reads the weapon, played by SDL.

Weapon_Audio_Clip :: struct {
	action:  weapon.Sound_Action,
	// Stereo at AUDIO_RATE.
	samples: []f32,
}

Weapon_Audio :: struct {
	found: usecases.Weapon_Sounds,
	clips: []Weapon_Audio_Clip,
}

@(private = "file")
AUDIO_RATE :: 48000
// Longer is music or ambience, not an action.
@(private = "file")
AUDIO_SECONDS_MAX :: 15
// How many of an action's sounds take turns.
@(private = "file")
AUDIO_VARIANTS :: 8
@(private = "file")
AUDIO_BYTES_MAX :: 64 << 20
@(private = "file")
VOICES :: 12

@(private = "file")
wa: struct {
	device: sdl.AudioDeviceID,
	failed: bool,
	voices: [VOICES]^sdl.AudioStream,
	next:   int,
	turn:   [weapon.Sound_Action]int,
}

// What is heard for each of a weapon's actions, decoded; a file that cannot
// be is left out with its reason.
weapon_audio_load :: proc(s: usecases.Services, path: string, setup: ^weapon.Weapon_Setup) -> (out: Weapon_Audio) {
	found := usecases.weapon_sounds_chosen(s, path, setup)
	sounds := make([dynamic]usecases.Weapon_Sound)
	skipped := make([dynamic]usecases.Weapon_Sound_Skipped)
	append(&skipped, ..found.skipped)
	clips := make([dynamic]Weapon_Audio_Clip)
	count: [weapon.Sound_Action]int
	for sound in found.sounds {
		if count[sound.action] >= AUDIO_VARIANTS {
			append(&skipped, usecases.Weapon_Sound_Skipped{sound.path, "eight others already take turns for its action"})
			continue
		}
		samples, reason := audio_decode(s, sound.path)
		if reason != "" {
			append(&skipped, usecases.Weapon_Sound_Skipped{sound.path, reason})
			continue
		}
		count[sound.action] += 1
		append(&sounds, sound)
		append(&clips, Weapon_Audio_Clip{sound.action, samples})
	}
	return {{sounds[:], skipped[:]}, clips[:]}
}

// An attachment's shot sound, or why it is not heard.
Attach_Sound :: struct {
	path:    string,
	samples: []f32,
	error:   string,
}

weapon_attach_sounds_load :: proc(s: usecases.Services, list: []weapon.Attachment) -> []Attach_Sound {
	out := make([dynamic]Attach_Sound)
	next: for part in list {
		if part.sound == "" {
			continue
		}
		for have in out {
			if have.path == part.sound {
				continue next
			}
		}
		sound := Attach_Sound{path = part.sound}
		sound.samples, sound.error = audio_decode(s, part.sound)
		append(&out, sound)
	}
	return out[:]
}

@(private = "file")
audio_decode :: proc(s: usecases.Services, path: string) -> (samples: []f32, reason: string) {
	data, ok := s.files.read_file(path, context.temp_allocator)
	if !ok || len(data) == 0 {
		return nil, "it could not be read"
	}
	if len(data) > AUDIO_BYTES_MAX {
		return nil, "it is too large for one action"
	}
	config := ma.decoder_config_init(.f32, 2, AUDIO_RATE)
	decoder: ma.decoder
	if ma.decoder_init_memory(raw_data(data), len(data), &config, &decoder) != .SUCCESS {
		return nil, "it is not sound this can read"
	}
	defer ma.decoder_uninit(&decoder)
	pcm := make([]f32, (AUDIO_SECONDS_MAX * AUDIO_RATE + 1) * 2, context.temp_allocator)
	frames: u64
	_ = ma.decoder_read_pcm_frames(&decoder, raw_data(pcm), u64(len(pcm) / 2), &frames)
	switch {
	case frames == 0:
		return nil, "it is not sound this can read"
	case frames > AUDIO_SECONDS_MAX * AUDIO_RATE:
		return nil, "it is longer than 15 seconds, too long for one action"
	}
	return slice.clone(pcm[:frames * 2]), ""
}

weapon_audio_has :: proc(action: weapon.Sound_Action) -> bool {
	for clip in app.weapon.shown.weapon.sounds.clips {
		if clip.action == action {
			return true
		}
	}
	return false
}

// Plays the action's sound, the next of its variants; nothing for an action
// the weapon has none for.
weapon_audio_play :: proc(action: weapon.Sound_Action, muted: bool) {
	if muted || !weapon_audio_has(action) || !audio_open() {
		return
	}
	clips := app.weapon.shown.weapon.sounds.clips
	count := 0
	for clip in clips {
		count += clip.action == action ? 1 : 0
	}
	pick := wa.turn[action] % count
	wa.turn[action] += 1
	for clip in clips {
		if clip.action != action {
			continue
		}
		if pick > 0 {
			pick -= 1
			continue
		}
		audio_voice(clip.samples, weapon.SOUND_ACTIONS[action].volume)
		return
	}
}

// Plays a sound of its own, such as an attachment's shot.
weapon_audio_play_samples :: proc(samples: []f32, muted: bool, volume: f32 = 1) {
	if !muted && len(samples) > 0 && audio_open() {
		audio_voice(samples, volume)
	}
}

// In a free voice, else the one that started first.
@(private = "file")
audio_voice :: proc(samples: []f32, volume: f32) {
	at := wa.next
	for k in 0 ..< VOICES {
		if i := (wa.next + k) % VOICES; sdl.GetAudioStreamQueued(wa.voices[i]) <= 0 {
			at = i
			break
		}
	}
	wa.next = (at + 1) % VOICES
	voice := wa.voices[at]
	_ = sdl.ClearAudioStream(voice)
	// Room for shots over one another.
	_ = sdl.SetAudioStreamGain(voice, 0.6 * volume)
	_ = sdl.PutAudioStreamData(voice, raw_data(samples), i32(len(samples) * size_of(f32)))
	_ = sdl.FlushAudioStream(voice)
}

// The sound device, opened by the first sound a test plays.
@(private = "file")
audio_open :: proc() -> bool {
	if wa.device != 0 || wa.failed {
		return !wa.failed
	}
	wa.failed = true
	if !sdl.InitSubSystem({.AUDIO}) {
		return false
	}
	spec := sdl.AudioSpec{.F32, 2, AUDIO_RATE}
	wa.device = sdl.OpenAudioDevice(sdl.AUDIO_DEVICE_DEFAULT_PLAYBACK, &spec)
	if wa.device == 0 {
		sdl.QuitSubSystem({.AUDIO})
		return false
	}
	for &voice in wa.voices {
		voice = sdl.CreateAudioStream(&spec, &spec)
		if voice == nil || !sdl.BindAudioStream(wa.device, voice) {
			weapon_audio_close()
			wa.failed = true
			return false
		}
	}
	wa.failed = false
	return true
}

weapon_audio_stop :: proc() {
	for voice in wa.voices {
		if voice != nil {
			_ = sdl.ClearAudioStream(voice)
		}
	}
}

weapon_audio_close :: proc() {
	for voice in wa.voices {
		if voice != nil {
			sdl.DestroyAudioStream(voice)
		}
	}
	if wa.device != 0 {
		sdl.CloseAudioDevice(wa.device)
		sdl.QuitSubSystem({.AUDIO})
	}
	wa = {}
}

// Why the sounds are not heard; "" when they are.
weapon_audio_note :: proc() -> string {
	return wa.failed ? "This computer has no sound output, so they are not heard." : ""
}

file_name :: proc(path: string) -> string {
	return filepath.base(path)
}
