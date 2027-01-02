package domain

import "core:strings"

// Names to type: models, clips, bones, sounds, surfaces, folders. A few letters
// find them, wherever they stand in the name, and one that does not exist is
// told the nearest that does.

Suggest_Index :: struct {
	names: []string,
	// As they are compared: in lower case, / between folders.
	plain: []string,
	// Where the last part of each begins, and the letters it has.
	stems: []i32,
	masks: []u64,
	known: map[string]i32,
}

suggest_index :: proc(names: []string, allocator := context.allocator) -> (x: Suggest_Index) {
	context.allocator = allocator
	x.names = names
	x.plain = make([]string, len(names))
	x.stems = make([]i32, len(names))
	x.masks = make([]u64, len(names))
	x.known = make(map[string]i32, len(names))
	for name, i in names {
		plain := suggest_plain(name)
		x.plain[i] = plain
		x.stems[i] = i32(strings.last_index_byte(plain, '/') + 1)
		x.masks[i] = suggest_mask(plain)
		if plain not_in x.known {
			x.known[plain] = i32(i)
		}
	}
	return
}

suggest_plain :: proc(name: string, allocator := context.allocator) -> string {
	lower := strings.to_lower(name, allocator)
	bytes := transmute([]u8)lower
	for &c in bytes {
		if c == '\\' {
			c = '/'
		}
	}
	return lower
}

@(private = "file")
suggest_mask :: proc "contextless" (s: string) -> (mask: u64) {
	for c in transmute([]u8)s {
		mask |= 1 << suggest_bit(c)
	}
	return
}

// Letters and digits have a bit each, all else shares one: it tells nothing.
@(private = "file")
suggest_bit :: proc "contextless" (c: u8) -> u64 {
	switch c {
	case 'a' ..= 'z':
		return u64(c - 'a')
	case '0' ..= '9':
		return u64(c - '0') + 26
	}
	return 63
}

// Whether a name is one of them, as it was typed but for case and slashes.
suggest_has :: proc(x: ^Suggest_Index, name: string) -> bool {
	return suggest_plain(strings.trim_space(name), context.temp_allocator) in x.known
}

SUGGEST_MOST :: 12

Suggest_Match :: struct {
	index, score: i32,
}

// A search goes on over several frames when there is much to look through.
Suggest_Search :: struct {
	// In lower case; the searcher keeps it as long as the search.
	query:   string,
	best:    [SUGGEST_MOST]Suggest_Match,
	count:   int,
	// How many names matched, and the next one to look at.
	found:   int,
	next:    int,
	// The nearest name, looked for once nothing matches.
	closest: int,
	off:     int,
	// Looking for the nearest; over.
	nearest: bool,
	done:    bool,
}

suggest_start :: proc(query: string) -> Suggest_Search {
	return {query = query, closest = -1, off = suggest_allowed(len(query)) + 1}
}

// Looks at up to so many names more. Reports whether the search is over.
suggest_step :: proc(x: ^Suggest_Index, s: ^Suggest_Search, most: int) -> bool {
	if s.done {
		return true
	}
	mask := suggest_mask(s.query) &~ (1 << 63)
	last := min(s.next + most, len(x.names))
	if !s.nearest {
		for i in s.next ..< last {
			if x.masks[i] & mask != mask {
				continue
			}
			score := suggest_score(x.plain[i], int(x.stems[i]), s.query)
			if score <= 0 {
				continue
			}
			s.found += 1
			suggest_put(x, s, {i32(i), i32(score)})
		}
	} else {
		for i in s.next ..< last {
			stem := x.plain[i][x.stems[i]:]
			off := suggest_distance(s.query, stem, s.off - 1)
			if dot := strings.last_index_byte(stem, '.'); dot > 0 {
				off = min(off, suggest_distance(s.query, stem[:dot], s.off - 1))
			}
			if off < s.off {
				s.off, s.closest = off, i
			}
		}
	}
	s.next = last
	if last == len(x.names) {
		if !s.nearest && s.found == 0 && len(s.query) > 2 {
			s.nearest, s.next = true, 0
		} else {
			s.done = true
		}
	}
	return s.done
}

@(private = "file")
suggest_put :: proc(x: ^Suggest_Index, s: ^Suggest_Search, m: Suggest_Match) {
	before :: proc(x: ^Suggest_Index, a, b: Suggest_Match) -> bool {
		if a.score != b.score {
			return a.score > b.score
		}
		if la, lb := len(x.plain[a.index]), len(x.plain[b.index]); la != lb {
			return la < lb
		}
		return x.plain[a.index] < x.plain[b.index]
	}
	if s.count == SUGGEST_MOST && !before(x, m, s.best[s.count - 1]) {
		return
	}
	at := min(s.count, SUGGEST_MOST - 1)
	for at > 0 && before(x, m, s.best[at - 1]) {
		s.best[at] = s.best[at - 1]
		at -= 1
	}
	s.best[at] = m
	s.count = min(s.count + 1, SUGGEST_MOST)
}

// How well a name fits what was typed; 0 when it does not. Words may come in
// any order; each is best whole at the start of the name, then at the start of
// a word, then anywhere, then as letters in their order.
suggest_score :: proc(name: string, stem: int, query: string) -> int {
	rest := query
	total, words := 0, 0
	for word in strings.split_iterator(&rest, " ") {
		if word == "" {
			continue
		}
		score := suggest_word(name, stem, word)
		if score == 0 {
			return 0
		}
		total += score
		words += 1
	}
	return words == 0 ? 1 : total / words
}

@(private = "file")
suggest_word :: proc(name: string, stem: int, word: string) -> int {
	last := name[stem:]
	switch {
	case last == word, strings.has_prefix(last, word) && last[len(word)] == '.':
		return 1000
	case strings.has_prefix(last, word):
		return 900
	case strings.has_prefix(name, word):
		return 700
	}
	best := 0
	for from := 0; from < len(name); {
		at := strings.index(name[from:], word)
		if at < 0 {
			break
		}
		at += from
		best = max(best, suggest_new_word(name, at) ? 600 : 400, at >= stem ? (suggest_new_word(name, at) ? 800 : 500) : 0)
		from = at + 1
	}
	if best > 0 {
		return best
	}
	// Its letters in order, counted for how few runs they stand in.
	at, runs, previous := 0, 0, -2
	for c in transmute([]u8)word {
		for at < len(name) && name[at] != c {
			at += 1
		}
		if at == len(name) {
			return 0
		}
		if at != previous + 1 {
			runs += suggest_new_word(name, at) ? 1 : 2
		}
		previous = at
		at += 1
	}
	return max(1, 300 - 300 * runs / (2 * len(word) + 1))
}

@(private = "file")
suggest_new_word :: proc "contextless" (name: string, at: int) -> bool {
	if at == 0 {
		return true
	}
	switch name[at - 1] {
	case 'a' ..= 'z', '0' ..= '9':
		return false
	}
	return true
}

// How many slips a name of this length may have and still be meant.
@(private = "file")
suggest_allowed :: proc "contextless" (length: int) -> int {
	return length <= 2 ? 0 : length <= 4 ? 1 : length <= 7 ? 2 : 3
}

// Letters to add, leave out, change or swap to make one of the other; most + 1
// when it takes more.
suggest_distance :: proc(a, b: string, most: int) -> int {
	LONGEST :: 96
	if abs(len(a) - len(b)) > most || len(a) > LONGEST || len(b) > LONGEST || most < 0 {
		return most + 1
	}
	rows: [3][LONGEST + 1]int
	for &v, j in rows[1][:len(b) + 1] {
		v = j
	}
	for i in 1 ..= len(a) {
		two, one, now := &rows[(i + 2) % 3], &rows[i % 3], &rows[(i + 1) % 3]
		now[0] = i
		low := i
		for j in 1 ..= len(b) {
			v := min(one[j] + 1, now[j - 1] + 1, one[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
			if i > 1 && j > 1 && a[i - 1] == b[j - 2] && a[i - 2] == b[j - 1] {
				v = min(v, two[j - 2] + 1)
			}
			now[j] = v
			low = min(low, v)
		}
		if low > most {
			return most + 1
		}
	}
	return min(rows[(len(a) + 1) % 3][len(b)], most + 1)
}
