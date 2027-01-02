package presenters

import "core:slice"
import "core:strings"

// One command's part of the text `toolgun help` prints. That text is the only
// one: its lines after "Usage:", to the first empty one, begin with
// "  toolgun COMMAND [SUB]" and go on further in, and each paragraph after them
// begins with the command it is about.

@(private = "file")
Usage_Entry :: struct {
	command: string,
	// "" when what follows the command is an argument.
	sub:     string,
	text:    string,
}

@(private = "file")
usage_split :: proc(text: string) -> (entries: []Usage_Entry, about: []string) {
	HEAD :: "\nUsage:\n"
	LINE :: "  toolgun "
	from := strings.index(text, HEAD) + len(HEAD)
	size := strings.index(text[from:], "\n\n") + 1
	list := make([dynamic]Usage_Entry, context.temp_allocator)
	lines := text[from:][:size]
	start := 0
	for start < len(lines) {
		end := start
		for {
			end += strings.index_byte(lines[end:], '\n') + 1
			if end >= len(lines) || strings.has_prefix(lines[end:], LINE) {
				break
			}
		}
		entry := lines[start:end]
		words := strings.fields(entry[len(LINE):], context.temp_allocator)
		append(&list, Usage_Entry{words[0], len(words) > 1 && is_word(words[1]) ? words[1] : "", entry})
		start = end
	}
	return list[:], strings.split(strings.trim_space(text[from + size:]), "\n\n", context.temp_allocator)
}

// A command's own word: not a FILE, a --flag or [something].
@(private = "file")
is_word :: proc(s: string) -> bool {
	for c, i in s {
		if !(c >= 'a' && c <= 'z' || c == '-' && i > 0) {
			return false
		}
	}
	return s != ""
}

usage_known :: proc(text, command: string) -> bool {
	entries, _ := usage_split(text)
	for e in entries {
		if e.command == command {
			return true
		}
	}
	return false
}

// The commands, or the words that may follow one.
usage_words :: proc(text, command: string, allocator := context.temp_allocator) -> []string {
	entries, _ := usage_split(text)
	words := make([dynamic]string, allocator)
	for e in entries {
		word := command == "" ? e.command : e.command == command ? e.sub : ""
		if word != "" && !slice.contains(words[:], word) {
			append(&words, word)
		}
	}
	return words[:]
}

@(private = "file")
usage_sub :: proc(entries: []Usage_Entry, command, word: string) -> string {
	for e in entries {
		if e.command == command && e.sub == word {
			return word
		}
	}
	return ""
}

// The usage lines of a command, or of one of its subcommands when sub names
// one: what follows a command may as well be a file.
usage_lines :: proc(text, command, sub: string, allocator := context.temp_allocator) -> string {
	entries, _ := usage_split(text)
	chosen := usage_sub(entries, command, sub)
	b := strings.builder_make(allocator)
	strings.write_string(&b, "Usage:\n")
	for e in entries {
		if e.command == command && (chosen == "" || e.sub == chosen) {
			strings.write_string(&b, e.text)
		}
	}
	return strings.to_string(b)
}

// The same with the paragraphs about it.
usage_of :: proc(text, command, sub: string, allocator := context.temp_allocator) -> string {
	entries, about := usage_split(text)
	chosen := usage_sub(entries, command, sub)
	b := strings.builder_make(allocator)
	strings.write_string(&b, usage_lines(text, command, sub))
	for paragraph in about {
		words := strings.fields(paragraph, context.temp_allocator)
		if words[0] != command {
			continue
		}
		of := len(words) > 1 ? usage_sub(entries, command, words[1]) : ""
		if chosen == "" || of == "" || of == chosen {
			strings.write_string(&b, "\n")
			strings.write_string(&b, paragraph)
			strings.write_string(&b, "\n")
		}
	}
	return strings.to_string(b)
}

// What to type for it: "toolgun retarget convert --help".
usage_help_command :: proc(text, command, sub: string, allocator := context.temp_allocator) -> string {
	entries, _ := usage_split(text)
	chosen := usage_sub(entries, command, sub)
	return strings.concatenate({"toolgun ", command, chosen != "" ? " " : "", chosen, " --help"}, allocator)
}
