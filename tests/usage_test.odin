package tests

import "core:strings"
import "core:testing"

import "../src/domain"
import "../src/presenters"

@(private = "file")
TEXT :: `tool, for tests

Usage:
  toolgun rig FILE [--to NEW]
                          [--json]
    Needs a mesh.
  toolgun retarget map FILE
  toolgun retarget convert FILE [--to NEW]
  toolgun help

FILE is anything.

rig fits bones.

retarget reads clips.

retarget map shows roles.

retarget convert writes clips.
`

// A command's help has its own lines and paragraphs and no one else's; what
// follows it may be a file as well as a subcommand.
@(test)
usage_is_cut_by_command :: proc(t: ^testing.T) {
	rig := presenters.usage_of(TEXT, "rig", "map")
	testing.expect_value(t, rig, "Usage:\n  toolgun rig FILE [--to NEW]\n                          [--json]\n    Needs a mesh.\n\nrig fits bones.\n")
	all := presenters.usage_of(TEXT, "retarget", "file.fbx")
	testing.expect_value(t, strings.count(all, "retarget "), 5)
	one := presenters.usage_of(TEXT, "retarget", "convert")
	testing.expect_value(t, one, "Usage:\n  toolgun retarget convert FILE [--to NEW]\n\nretarget reads clips.\n\nretarget convert writes clips.\n")
	testing.expect_value(t, presenters.usage_lines(TEXT, "help", ""), "Usage:\n  toolgun help\n")
	testing.expect_value(t, presenters.usage_help_command(TEXT, "retarget", "map"), "toolgun retarget map --help")
	testing.expect(t, !presenters.usage_known(TEXT, "FILE") && !presenters.usage_known(TEXT, "ri"))
	testing.expect_value(t, strings.join(presenters.usage_words(TEXT, ""), " ", context.temp_allocator), "rig retarget help")
	testing.expect_value(t, strings.join(presenters.usage_words(TEXT, "retarget"), " ", context.temp_allocator), "map convert")
}

@(test)
nearest_word_is_what_was_meant :: proc(t: ^testing.T) {
	words := []string{"rig", "retarget", "ragdoll", "check", "convert", "damping", "duplicate", "human-male", "human-female", "--dry-run", "--to"}
	for pair in ([?][2]string {
		{"rigg", "rig"},
		{"RIG", "rig"},
		{"rgi", "rig"},
		{"dampening", "damping"},
		{"retraget", "retarget"},
		{"chekc", "check"},
		{"conv", "convert"},
		{"--dryrun", "--dry-run"},
		{"human-mael", "human-male"},
		// Nothing near, or as near to two as to one's beginning.
		{"banana", ""},
		{"human", ""},
		{"r", ""},
		{"", ""},
	}) {
		testing.expect_value(t, domain.nearest_word(pair[0], words), pair[1])
	}
}
