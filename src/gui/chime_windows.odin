package main

import win "core:sys/windows"

import "../usecases"

// Windows plays the chime from memory and returns at once.
chime_run :: proc(s: usecases.Services) {
	// With SND_MEMORY the "name" is the WAV's bytes.
	_ = win.PlaySoundW(transmute(win.LPCWSTR)raw_data(chime_sound), nil, win.SND_MEMORY | win.SND_ASYNC | win.SND_NODEFAULT)
}
