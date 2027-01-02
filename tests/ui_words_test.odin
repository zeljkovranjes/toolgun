package tests

import "core:odin/tokenizer"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:testing"

// "Click Write sway" sent people to a button that had been called Save sway for
// months: what a text says to press has to be there under that name.
@(test)
texts_name_what_is_there :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	Text :: struct {
		file:  string,
		line:  int,
		words: string,
	}
	texts := make([dynamic]Text)
	names := make(map[string]bool)
	// What is pressed in other programs.
	for other in ([?]string{"Apply", "Install", "Remember me", "Play", "Esc", "Enter", "Delete", "Carried with", "Nobody"}) {
		names[other] = true
	}
	plain :: proc(s: string) -> string {
		return strings.trim_right(s, "…:. ")
	}
	for folder in ([?]string{"gui", "presenters", "usecases", "domain"}) {
		files, _ := filepath.glob(join(#directory, "..", "src", folder, "*.odin"))
		testing.expectf(t, len(files) > 0, "no sources in %s", folder)
		for path in files {
			if strings.has_suffix(path, "_test.odin") {
				continue
			}
			source, _ := os.read_entire_file(path, context.allocator)
			scanner: tokenizer.Tokenizer
			tokenizer.init(&scanner, string(source), path, nil)
			for token := tokenizer.scan(&scanner); token.kind != .EOF; token = tokenizer.scan(&scanner) {
				if token.kind != .String || token.text[0] != '"' {
					continue
				}
				words, _, _ := strconv.unquote_string(token.text)
				append(&texts, Text{filepath.base(path), token.pos.line, words})
				if folder == "gui" || folder == "presenters" {
					names[plain(words)] = true
					// Before a unit, a number or a size that is shown with it.
					for end in ([?]string{" (", "  ", " · ", " %"}) {
						if at := strings.index(words, end); at > 0 {
							names[words[:at]] = true
						}
					}
				}
			}
		}
	}
	// The longest name there is at the start of rest.
	known :: proc(names: map[string]bool, rest, whole: string) -> bool {
		for end := len(rest); end > 1; end -= 1 {
			letter := end < len(rest) ? rest[end] : ' '
			if letter >= 'a' && letter <= 'z' || letter >= 'A' && letter <= 'Z' || rest[:end] == whole {
				continue
			}
			if names[plain(rest[:end])] {
				return true
			}
		}
		return false
	}
	looked := 0
	for text in texts {
		for verb in ([?]string{"ress ", "lick ", "hoose ", "ick "}) {
			rest := text.words
			for {
				at := strings.index(rest, verb)
				if at < 0 {
					break
				}
				rest = rest[at + len(verb):]
				if rest == "" || rest[0] < 'A' || rest[0] > 'Z' {
					continue
				}
				looked += 1
				testing.expectf(t, known(names, rest, text.words), "%s(%d) names what is not there: %s", text.file, text.line, text.words)
			}
		}
	}
	testing.expect(t, looked > 20, "it found no texts to look at")
}
