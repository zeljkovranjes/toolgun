package tests

import "core:testing"

import "../src/presenters"

// People look for a tool by what they have or want, not by its name.
@(test)
a_tool_is_found_by_the_words_people_use :: proc(t: ^testing.T) {
	for want in ([?]struct {
			typed: string,
			tool:  presenters.Tool,
		}{{"skeleton", .Rigger}, {"mocap", .Retargeter}, {"ragdoll", .Physics}, {"gun", .Weapon}, {"unity", .Import}, {"shatter", .Gibs}, {"upload", .Publish}, {"lod", .Lod}}) {
		found := presenters.find_all(want.typed)
		if !testing.expectf(t, len(found) > 0, "%s finds nothing", want.typed) {
			continue
		}
		link, is_tool := found[0].(presenters.Tool_Link)
		testing.expectf(t, is_tool && link.tool == want.tool, "%s finds %v first", want.typed, found[0])
	}
}

@(test)
a_setting_is_found_by_other_words_for_it :: proc(t: ^testing.T) {
	for want in ([?][2]string{{"opengl", "Normal map direction"}, {"holdtype", "How a weapon is held"}, {"license", "Licence of a published model"}, {"smart port", "Smart Port"}, {"smartport", "Smart Port"}, {"animgraph", "Smart Port"}, {"video", "Motion capture"}, {"hug", "Two characters that touch"}}) {
		seen := false
		for found in presenters.find_all(want[0]) {
			if setting, is := found.(^presenters.Setting); is {
				seen ||= setting.name == want[1]
			}
		}
		testing.expectf(t, seen, "%s does not find %s", want[0], want[1])
	}
}
