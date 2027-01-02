package usecases

import "core:strings"

// Guides for an agent (or a person) who is asked for a whole creature or
// character and not for one tool: the order of work and what each step has to
// reach. The command line and the editor's MCP tools give the same text.

Guide :: struct {
	name:  string,
	about: string,
	text:  string,
}

GUIDES := [?]Guide {
	{"creature", "a monster, an animal, a robot or any other new body", #load("../../assets/guides/creature.md", string)},
	{"person", "a human character, after the creature guide", #load("../../assets/guides/person.md", string)},
}

// The guide of a name, or of a word people use for the same thing.
guide_find :: proc(name: string) -> (guide: Guide, ok: bool) {
	word := strings.to_lower(strings.trim_space(name), context.temp_allocator)
	switch word {
	case "monster", "animal", "enemy", "robot", "boss":
		word = "creature"
	case "human", "character", "npc", "people":
		word = "person"
	}
	for g in GUIDES {
		if g.name == word {
			return g, true
		}
	}
	return
}
