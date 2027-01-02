package jsondoc

import "core:strings"

// Changes in a document's text at one place, every other byte as it was: the
// user's comments, order, spacing and numbers stay. The text is one that parse
// takes, and keys lead from its outermost object down, matched as get does.

// The text with a value under these keys: in place of the one that is there, or
// behind the others. Objects on the way that are not there are made; ok is false
// when something else is in the way.
text_set :: proc(text: string, keys: []string, value: Value, allocator := context.allocator) -> (out: string, ok: bool) {
	open := skip(text, 0)
	for key, depth in keys {
		if open >= len(text) || text[open] != '{' {
			return text, false
		}
		items, close := items_of(text, open)
		found := item_named(text, items, key)
		if found < 0 {
			made := value
			#reverse for under in keys[depth + 1:] {
				object := make(Object, 0, 1, context.temp_allocator)
				append(&object, Member{under, made})
				made = object
			}
			return item_add(text, open, close, items, key, made, depth > 0, allocator), true
		}
		open = items[found].value
	}
	return splice(text, {{open, value_end(text, open), laid_out(text, line_indent(text, open), value)}}, allocator), true
}

// The text with a value at the end of the list under these keys, which is made
// when it is not there.
text_append :: proc(text: string, keys: []string, value: Value, allocator := context.allocator) -> (out: string, ok: bool) {
	open, found := text_find(text, keys)
	if !found {
		list := make(Array, 0, 1, context.temp_allocator)
		append(&list, value)
		return text_set(text, keys, list, allocator)
	}
	if text[open] != '[' {
		return text, false
	}
	items, close := items_of(text, open)
	return item_add(text, open, close, items, "", value, true, allocator), true
}

// The text without the value under these keys, and its key. What held only that
// goes too, but for the outermost object and what has a comment in it.
text_remove :: proc(text: string, keys: []string, allocator := context.allocator) -> string {
	if len(keys) == 0 {
		return text
	}
	open, found := text_find(text, keys[:len(keys) - 1])
	if !found || text[open] != '{' {
		return text
	}
	items, close := items_of(text, open)
	at := item_named(text, items, keys[len(keys) - 1])
	if at < 0 {
		return text
	}
	if len(items) == 1 && len(keys) > 1 && bare(text[open + 1:items[0].start]) && bare(text[items[0].end:close]) {
		return text_remove(text, keys[:len(keys) - 1], allocator)
	}
	return item_remove(text, items, at, allocator)
}

// The text without one value of the list under these keys; the list goes with its
// last one, as text_remove takes it.
text_remove_item :: proc(text: string, keys: []string, index: int, allocator := context.allocator) -> string {
	open, found := text_find(text, keys)
	if !found || text[open] != '[' {
		return text
	}
	items, close := items_of(text, open)
	if index < 0 || index >= len(items) {
		return text
	}
	if len(items) == 1 && bare(text[open + 1:items[0].start]) && bare(text[items[0].end:close]) {
		return text_remove(text, keys, allocator)
	}
	return item_remove(text, items, index, allocator)
}

// Where the value under these keys begins.
@(private = "file")
text_find :: proc(text: string, keys: []string) -> (at: int, found: bool) {
	at = skip(text, 0)
	for key in keys {
		if at >= len(text) || text[at] != '{' {
			return
		}
		items, _ := items_of(text, at)
		k := item_named(text, items, key)
		if k < 0 {
			return
		}
		at = items[k].value
	}
	return at, at < len(text)
}

// A member of an object, from its key, or a value of a list: where it begins,
// where its value does and where that ends.
@(private = "file")
Item :: struct {
	start, value, end: int,
}

// What is in the object or list that opens here, and where that closes.
@(private = "file")
items_of :: proc(text: string, open: int) -> (items: []Item, close: int) {
	list := make([dynamic]Item, context.temp_allocator)
	closing := text[open] == '{' ? byte('}') : byte(']')
	at := skip(text, open + 1)
	for at < len(text) && text[at] != closing {
		item := Item{start = at, value = at}
		if closing == '}' {
			// The colon is behind the key.
			item.value = skip(text, skip(text, value_end(text, at)) + 1)
		}
		item.end = value_end(text, item.value)
		append(&list, item)
		at = skip(text, item.end)
		if at < len(text) && text[at] == ',' {
			at = skip(text, at + 1)
		}
	}
	return list[:], at
}

// The last member of this name: the one that counts.
@(private = "file")
item_named :: proc(text: string, items: []Item, key: string) -> int {
	#reverse for item, k in items {
		value, _, ok := parse(text[item.start:value_end(text, item.start)], context.temp_allocator)
		if name, is_text := value.(string); ok && is_text && strings.equal_fold(name, key) {
			return k
		}
	}
	return -1
}

// Puts an item behind the others: on a line of its own, or beside them where they
// share one and it is short.
@(private = "file")
item_add :: proc(text: string, open, close: int, items: []Item, key: string, value: Value, inner: bool, allocator := context.allocator) -> string {
	_, is_object := value.(Object)
	named :: proc(key, value: string) -> string {
		return key == "" ? value : strings.concatenate({to_string(key, context.temp_allocator), ": ", value}, context.temp_allocator)
	}
	if len(items) > 0 && inner && !is_object && !strings.contains(text[open:close], "\n") {
		return splice(text, {{items[len(items) - 1].end, items[len(items) - 1].end, strings.concatenate({", ", named(key, to_line(value, context.temp_allocator))}, context.temp_allocator)}}, allocator)
	}
	newline := strings.contains(text, "\r\n") ? "\r\n" : "\n"
	outer := line_indent(text, open)
	indent := strings.concatenate({outer, "  "}, context.temp_allocator)
	if len(items) > 0 && own_line(text, items[0].start) {
		indent = line_indent(text, items[0].start)
	}
	// Behind the last comment, which is about what stands before it.
	last := len(items) > 0 ? items[len(items) - 1].end : open + 1
	at := last
	for k := last; k < close; {
		if text[k] == '/' {
			k = comment_end(text, k)
			at = k
		} else {
			k += 1
		}
	}
	added := strings.concatenate({newline, indent, named(key, laid_out(text, indent, value)), strings.contains(text[at:close], "\n") ? "" : strings.concatenate({newline, outer}, context.temp_allocator)}, context.temp_allocator)
	comma := len(items) > 0 ? "," : ""
	if at == last {
		return splice(text, {{at, at, strings.concatenate({comma, added}, context.temp_allocator)}}, allocator)
	}
	return splice(text, {{last, last, comma}, {at, at, added}}, allocator)
}

// Takes an item out with its comma; comments beside it stay.
@(private = "file")
item_remove :: proc(text: string, items: []Item, index: int, allocator := context.allocator) -> string {
	item := items[index]
	from, to := item.start, item.end
	edits := make([dynamic]Edit, 0, 2, context.temp_allocator)
	if index + 1 < len(items) {
		to = skip(text, to) + 1
		if next := items[index + 1].start; bare(text[to:next]) && !strings.contains(text[to:next], "\n") {
			to = next
		}
	} else if index > 0 {
		comma := skip(text, items[index - 1].end)
		if bare(text[comma + 1:from]) {
			from = comma
		} else {
			append(&edits, Edit{comma, comma + 1, ""})
		}
	}
	// Alone on its line, it goes with the line.
	if start := from; text[start] != ',' && own_line(text, start) {
		end := to
		for end < len(text) && (text[end] == ' ' || text[end] == '\t' || text[end] == '\r') {
			end += 1
		}
		if end < len(text) && text[end] == '\n' {
			from, to = start - len(line_indent(text, start)), end + 1
		}
	}
	append(&edits, Edit{from, to, ""})
	return splice(text, edits[:], allocator)
}

@(private = "file")
Edit :: struct {
	from, to: int,
	with:     string,
}

// The edits are in the order of the text and do not overlap.
@(private = "file")
splice :: proc(text: string, edits: []Edit, allocator := context.allocator) -> string {
	b := strings.builder_make(0, len(text) + 64, allocator)
	at := 0
	for e in edits {
		strings.write_string(&b, text[at:e.from])
		strings.write_string(&b, e.with)
		at = e.to
	}
	strings.write_string(&b, text[at:])
	return strings.to_string(b)
}

// A value as it is written behind this indent, with the text's line ends.
@(private = "file")
laid_out :: proc(text, indent: string, value: Value) -> string {
	plain := to_string(value, context.temp_allocator)
	out, _ := strings.replace_all(plain, "\n", strings.concatenate({strings.contains(text, "\r\n") ? "\r\n" : "\n", indent}, context.temp_allocator), context.temp_allocator)
	return out
}

// The next place that is neither white space nor in a comment.
@(private = "file")
skip :: proc(text: string, from: int) -> int {
	at := from
	for at < len(text) {
		switch text[at] {
		case '/':
			at = comment_end(text, at)
		case ' ', '\t', '\r', '\n':
			at += 1
		case:
			// A byte order mark is before the document.
			if at == 0 && strings.has_prefix(text, "\ufeff") {
				at = len("\ufeff")
				continue
			}
			return at
		}
	}
	return at
}

@(private = "file")
comment_end :: proc(text: string, at: int) -> int {
	ends, along := "\n", 0
	if strings.has_prefix(text[at:], "/*") {
		ends, along = "*/", 2
	}
	if k := strings.index(text[at:], ends); k >= 0 {
		end := at + k + along
		// The line end is no part of a comment.
		return along == 0 && text[end - 1] == '\r' ? end - 1 : end
	}
	return len(text)
}

@(private = "file")
value_end :: proc(text: string, from: int) -> int {
	depth := 0
	for at := from; at < len(text); {
		switch text[at] {
		case '"':
			at += 1
			for at < len(text) && text[at] != '"' {
				at += text[at] == '\\' ? 2 : 1
			}
			at += 1
		case '{', '[':
			depth += 1
			at += 1
			continue
		case '}', ']':
			depth -= 1
			at += 1
		case '/', ' ', '\t', '\r', '\n', ',', ':':
			at = text[at] == '/' ? comment_end(text, at) : at + 1
			continue
		case:
			for at < len(text) && !strings.contains_rune(" \t\r\n,:/]}", rune(text[at])) {
				at += 1
			}
		}
		if depth == 0 {
			return at
		}
	}
	return len(text)
}

@(private = "file")
bare :: proc(text: string) -> bool {
	return strings.trim_space(text) == ""
}

// The white space a line begins with.
@(private = "file")
line_indent :: proc(text: string, at: int) -> string {
	start := strings.last_index_byte(text[:at], '\n') + 1
	end := start
	for end < len(text) && (text[end] == ' ' || text[end] == '\t') {
		end += 1
	}
	return text[start:end]
}

// Whether a line begins here, but for white space.
@(private = "file")
own_line :: proc(text: string, at: int) -> bool {
	start := strings.last_index_byte(text[:at], '\n') + 1
	return start > 0 && bare(text[start:at])
}
