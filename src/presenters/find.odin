package presenters

import "core:strings"

import "../domain"

// What a search of everything finds besides the tools: their settings, by the
// words a person would use for them.
Setting :: struct {
	name:    string,
	// More words for it, never shown.
	words:   string,
	part:    Tool_Part,
	// The page or step it is on, where a tool has them, the section it is
	// folded in and its control, by their ids in the window.
	page:    string,
	section: string,
	control: string,
}

Found :: union {
	Tool_Link,
	^Setting,
}

FOUND_MOST :: 14

@(private = "file")
fit :: proc(text, query: string) -> int {
	return domain.suggest_score(strings.to_lower(text, context.temp_allocator), 0, query)
}

// What a query finds, the best first: tools by their names, then settings, then
// tools by what they do. Nothing typed finds every tool in its order.
find_all :: proc(typed: string, allocator := context.temp_allocator) -> []Found {
	query := strings.to_lower(strings.trim_space(typed), context.temp_allocator)
	out := make([dynamic]Found, allocator)
	scores := make([dynamic]int, context.temp_allocator)
	put :: proc(out: ^[dynamic]Found, scores: ^[dynamic]int, f: Found, score: int) {
		at := len(out)
		for at > 0 && scores[at - 1] < score {
			at -= 1
		}
		inject_at(out, at, f)
		inject_at(scores, at, score)
	}
	for info, tool in TOOLS {
		if !tool_listed(tool) {
			continue
		}
		if query == "" {
			append(&out, Found(Tool_Link{tool = tool}))
			continue
		}
		best := Found(Tool_Link{tool = tool})
		score := fit(info.name, query) * 2
		for p, part in TOOL_PARTS {
			if p.tool != tool || p.name == "" {
				continue
			}
			if s := fit(p.name, query) * 2; s > score {
				best, score = Tool_Link{tool, part}, s
			}
		}
		// What it does counts only for whole words.
		if s := fit(info.summary, query); score == 0 && s >= 400 {
			score = s / 2
		}
		if score > 0 {
			put(&out, &scores, best, score)
		}
	}
	if query != "" {
		for &s in SETTINGS {
			score := fit(s.name, query)
			if w := fit(s.words, query); w >= 400 {
				score = max(score, w - 50)
			}
			// Letters that only happen to come in this order find too much.
			if score >= 200 {
				put(&out, &scores, &s, score)
			}
		}
		resize(&out, min(len(out), FOUND_MOST))
	}
	return out[:]
}

// The settings a search finds. Their ids are those of the windows.
SETTINGS := [?]Setting {
	{"Levels of detail", "lod reduce triangles polygon performance distance", .Lod, "", "", "lod-levels"},
}
