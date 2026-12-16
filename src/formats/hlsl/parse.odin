package hlsl

import "core:strings"

// The VFX wrapper's sections.
SECTION_NAMES := [?]string{"HEADER", "FEATURES", "MODES", "COMMON", "VS", "PS", "GS", "HS", "DS", "CS", "RTX", "PS_RTX", "PS_RENDER_STATE"}

Slang_Kind :: enum {
	None,
	Library,
	Surface,
	Post,
	Pass,
	Compute,
	Standalone,
}

Section :: struct {
	name:        string,
	line:        int,
	// Its tokens: first is the one after `{`, last the `}`'s own.
	first, last: int,
	// Byte offsets of its braces.
	open, close: int,
}

Combo_Kind :: enum u8 {
	Feature,
	Static,
	Dynamic,
}

// Feature( F_X, 0..1, "Group" ), StaticCombo( S_X, F_X, Sys( ALL ) ) or
// DynamicCombo( D_X, 0..3, Sys( ALL ) ).
Combo :: struct {
	kind:       Combo_Kind,
	name:       string,
	low, high:  int,
	// A static combo's feature (F_*), when it follows one.
	feature:    string,
	section:    string,
	line:       int,
	// The declaration, to its `;`.
	start, end: int,
}

// #define NAME VALUE
Define :: struct {
	name, value:            string,
	function_like:          bool,
	line:                   int,
	token:                  int,
	section:                string,
	// Where the value is in the source.
	value_start, value_end: int,
}

// static const TYPE NAME = VALUE; or a function's const TYPE NAME = VALUE;
Constant :: struct {
	name, type, value:      string,
	line:                   int,
	section:                string,
	// The function it is local to, or -1.
	function:               int,
	value_start, value_end: int,
}

// TYPE NAME < Attribute( "Key" ); Default( V ); >;
Attribute_Var :: struct {
	name, type, key, default_value: string,
	line:                           int,
	section:                        string,
}

Function :: struct {
	name, return_type: string,
	// The struct, class or namespace it is in ("" for a free function).
	owner:             string,
	line:              int,
	section:           string,
	// The body: first is the token after `{`, last the `}`'s own.
	first, last:       int,
}

Loop_Kind :: enum u8 {
	For,
	While,
	Do,
}

// A loop in a function. Token ranges are [from, to).
Loop :: struct {
	kind:              Loop_Kind,
	function:          int,
	// The loop it is in, or -1.
	parent:            int,
	token:             int,
	line:              int,
	// [unroll], [loop], [fastopt] before it, and its tokens.
	hint:              string,
	hint_from:         int,
	hint_to:           int,
	init, cond, step:  [2]int,
	body:              [2]int,
	// The variable a for loop counts with.
	variable:          string,
}

// A call: Name( … ) or object.Name( … ).
Call :: struct {
	name:      string,
	object:    string,
	// Owner::Name( … ): the owner.
	qualifier: string,
	token:     int,
	line:      int,
	function:  int,
	loop:      int,
	// The tokens between its parentheses.
	args:      [2]int,
}

// One branch of an #if: #if, #ifdef, #ifndef, #elif or #else, to the next
// branch or #endif.
Region :: struct {
	directive:            string,
	condition:            string,
	token:                int,
	line:                 int,
	// The tokens it covers, and the #endif's token.
	first, last, endif:   int,
	// The condition's place in the source.
	cond_start, cond_end: int,
	// The #if that opened the chain this branch is in.
	chain:                int,
}

Include :: struct {
	path:    string,
	line:    int,
	section: string,
}

Unit :: struct {
	path, source: string,
	tokens:       []Token,
	vfx:          bool,
	slang:        Slang_Kind,
	slang_header: int, // End of the contract import or engine pass header.
	sections:     [dynamic]Section,
	combos:       [dynamic]Combo,
	defines:      [dynamic]Define,
	constants:    [dynamic]Constant,
	attributes:   [dynamic]Attribute_Var,
	functions:    [dynamic]Function,
	loops:        [dynamic]Loop,
	calls:        [dynamic]Call,
	regions:      [dynamic]Region,
	includes:     [dynamic]Include,
}

// Words that look like calls but are not: statements and the built-in types'
// constructors.
@(private)
NOT_CALLS := [?]string{"if", "for", "while", "switch", "return", "do", "else", "case", "sizeof", "Sys", "Attribute", "Default", "Range", "UiType", "UiGroup"}

parse :: proc(source, path: string, allocator := context.allocator) -> (u: Unit) {
	context.allocator = allocator
	u.path, u.source = path, source
	u.tokens = tokenize(source)
	parse_sections(&u)
	parse_directives(&u)
	if len(u.sections) == 0 {
		scan(&u, 0, len(u.tokens), "")
	} else {
		for s in u.sections {
			scan(&u, s.first, s.last, s.name)
		}
	}
	if !u.vfx {
		parse_slang(&u)
	}
	return
}

// A .shader can be a legacy wrapper or a Slang module. An unrelated import
// before the contract does not change which syntax the compiler expects.
@(private)
parse_slang :: proc(u: ^Unit) {
	ts := u.tokens
	for t, i in ts {
		if t.text != "import" {
			continue
		}
		u.slang = .Library
		if i + 6 >= len(ts) || ts[i + 1].text != "sbox" || ts[i + 2].text != "." ||
		   ts[i + 4].text != "." || ts[i + 5].text != "v1" || ts[i + 6].text != ";" {
			continue
		}
		switch ts[i + 3].text {
		case "surface":
			u.slang = .Surface
		case "post":
			u.slang = .Post
		case "pass":
			u.slang = .Pass
		case "compute":
			u.slang = .Compute
		case:
			continue
		}
		u.slang_header = ts[i + 6].start + 1
		return
	}
	for inc in u.includes {
		if inc.path == "sbox/pass.slangh" {
			for t in ts {
				if t.kind == .Directive && t.line == inc.line {
					u.slang = .Standalone
					u.slang_header = t.start + len(t.text)
					return
				}
			}
		}
	}
}

// The section a token is in, or "".
section_of :: proc(u: ^Unit, token: int) -> string {
	for s in u.sections {
		if token >= s.first && token < s.last {
			return s.name
		}
	}
	return ""
}

@(private)
parse_sections :: proc(u: ^Unit) {
	tokens := u.tokens
	depth := 0
	for i := 0; i < len(tokens); i += 1 {
		t := tokens[i]
		if t.kind == .Directive {
			continue
		}
		if t.kind == .Punct {
			switch t.text {
			case "{":
				depth += 1
			case "}":
				depth -= 1
			}
			continue
		}
		if depth != 0 || t.kind != .Identifier {
			continue
		}
		known := false
		for name in SECTION_NAMES {
			known ||= t.text == name
		}
		next := next_token(tokens, i)
		if !known || next < 0 || tokens[next].text != "{" {
			continue
		}
		close := matching(tokens, next)
		if close < 0 {
			continue
		}
		append(&u.sections, Section{t.text, t.line, next + 1, close, tokens[next].start, tokens[close].start})
		u.vfx = true
		i = close
	}
}

// The index of the next token that is not a directive, or -1.
next_token :: proc(tokens: []Token, i: int) -> int {
	for j := i + 1; j < len(tokens); j += 1 {
		if tokens[j].kind != .Directive {
			return j
		}
	}
	return -1
}

// The index of the token before i that is not a directive, or -1.
previous_token :: proc(tokens: []Token, i: int) -> int {
	for j := i - 1; j >= 0; j -= 1 {
		if tokens[j].kind != .Directive {
			return j
		}
	}
	return -1
}

// The closer matching the opener at i ({, ( or [), or -1.
matching :: proc(tokens: []Token, i: int) -> int {
	open := tokens[i].text
	close := open == "{" ? "}" : open == "(" ? ")" : "]"
	depth := 0
	for j := i; j < len(tokens); j += 1 {
		t := tokens[j]
		if t.kind != .Punct {
			continue
		}
		if t.text == open {
			depth += 1
		} else if t.text == close {
			depth -= 1
			if depth == 0 {
				return j
			}
		}
	}
	return -1
}

// The text of tokens [from, to) as written in the source.
text_of :: proc(u: ^Unit, from, to: int) -> string {
	if from >= to || from < 0 || to > len(u.tokens) {
		return ""
	}
	last := u.tokens[to - 1]
	return u.source[u.tokens[from].start:last.start + len(last.text)]
}

@(private)
parse_directives :: proc(u: ^Unit) {
	// The open #if chains: the index in u.regions of each one's branch now open.
	open := make([dynamic]int, context.temp_allocator)
	chains := make([dynamic]int, context.temp_allocator)
	for t, i in u.tokens {
		if t.kind != .Directive {
			continue
		}
		body := strings.trim_left_space(t.text[1:])
		word_end := 0
		for word_end < len(body) && is_ident_char(body[word_end]) {
			word_end += 1
		}
		word := body[:word_end]
		rest := body[word_end:]
		rest_start := t.start + (len(t.text) - len(rest))
		// The condition or value, without a trailing comment, and its offset.
		trimmed, offset := directive_rest(rest)
		switch word {
		case "define":
			name_end := 0
			for name_end < len(trimmed) && is_ident_char(trimmed[name_end]) {
				name_end += 1
			}
			if name_end == 0 {
				continue
			}
			d := Define{name = trimmed[:name_end], line = t.line, token = i, section = section_of(u, i)}
			value := trimmed[name_end:]
			value_offset := offset + name_end
			if len(value) > 0 && value[0] == '(' {
				d.function_like = true
				close := strings.index_byte(value, ')')
				if close < 0 {
					continue
				}
				value = value[close + 1:]
				value_offset += close + 1
			}
			// Spaces and line continuations before the value are not part of it.
			lead := 0
			for lead < len(value) && (value[lead] == ' ' || value[lead] == '\t' || value[lead] == '\r' || value[lead] == '\n' || value[lead] == '\\') {
				lead += 1
			}
			d.value = strings.trim_space(value[lead:])
			d.value_start = rest_start + value_offset + lead
			d.value_end = d.value_start + len(d.value)
			append(&u.defines, d)
		case "include":
			p := strings.trim_space(trimmed)
			if len(p) >= 2 && (p[0] == '"' || p[0] == '<') {
				p = p[1:len(p) - 1]
			}
			append(&u.includes, Include{p, t.line, section_of(u, i)})
		case "if", "ifdef", "ifndef":
			r := Region{directive = word, condition = strings.trim_space(trimmed), token = i, line = t.line, first = i + 1, chain = len(u.regions)}
			r.cond_start = rest_start + offset + (len(trimmed) - len(strings.trim_left_space(trimmed)))
			r.cond_end = r.cond_start + len(r.condition)
			append(&chains, len(u.regions))
			append(&open, len(u.regions))
			append(&u.regions, r)
		case "elif", "else":
			if len(open) == 0 {
				continue
			}
			u.regions[open[len(open) - 1]].last = i
			r := Region{directive = word, condition = strings.trim_space(trimmed), token = i, line = t.line, first = i + 1, chain = chains[len(chains) - 1]}
			r.cond_start = rest_start + offset + (len(trimmed) - len(strings.trim_left_space(trimmed)))
			r.cond_end = r.cond_start + len(r.condition)
			open[len(open) - 1] = len(u.regions)
			append(&u.regions, r)
		case "endif":
			if len(open) == 0 {
				continue
			}
			u.regions[open[len(open) - 1]].last = i
			chain := chains[len(chains) - 1]
			for k in chain ..< len(u.regions) {
				if u.regions[k].chain == chain {
					u.regions[k].endif = i
				}
			}
			pop(&open)
			pop(&chains)
		}
	}
}

// A directive's text after its word, without a trailing // comment, and the
// offset of what is kept in it.
@(private)
directive_rest :: proc(rest: string) -> (text: string, offset: int) {
	end := len(rest)
	in_string := false
	for k := 0; k < len(rest); k += 1 {
		c := rest[k]
		if c == '"' {
			in_string = !in_string
		}
		if !in_string && c == '/' && k + 1 < len(rest) && (rest[k + 1] == '/' || rest[k + 1] == '*') {
			end = k
			break
		}
	}
	text = rest[:end]
	lead := len(text) - len(strings.trim_left_space(text))
	return strings.trim_right_space(text[lead:]), lead
}

@(private)
Scope_Kind :: enum u8 {
	Outer,
	Struct,
	Function,
	Block,
	Data,
}

@(private)
Scope :: struct {
	kind:  Scope_Kind,
	close: int,
	// A struct's, class's or namespace's name.
	name:  string,
}

@(private)
Open_Loop :: struct {
	index: int,
	// The last token of its body.
	end:   int,
}

// Reads declarations, functions, loops and calls in tokens [from, to).
@(private)
scan :: proc(u: ^Unit, from, to: int, section: string) {
	tokens := u.tokens
	scopes := make([dynamic]Scope, context.temp_allocator)
	loops := make([dynamic]Open_Loop, context.temp_allocator)
	function := -1
	in_function :: proc(scopes: []Scope) -> bool {
		for s in scopes {
			if s.kind == .Function {
				return true
			}
		}
		return false
	}
	for i := from; i < to; i += 1 {
		t := tokens[i]
		for len(scopes) > 0 && i > scopes[len(scopes) - 1].close {
			if scopes[len(scopes) - 1].kind == .Function {
				function = -1
			}
			pop(&scopes)
		}
		for len(loops) > 0 && i > loops[len(loops) - 1].end {
			pop(&loops)
		}
		if t.kind == .Directive {
			continue
		}
		inside := in_function(scopes[:])
		if t.kind == .Punct && t.text == "{" {
			close := matching(tokens, i)
			if close < 0 {
				close = to - 1
			}
			kind := Scope_Kind.Block
			name := ""
			if !inside {
				kind = .Data
				if function_name, return_type, ok := function_before(tokens, i); ok {
					kind = .Function
					function = len(u.functions)
					owner := ""
					for k := len(scopes) - 1; k >= 0; k -= 1 {
						if scopes[k].kind == .Struct {
							owner = scopes[k].name
							break
						}
					}
					append(&u.functions, Function{function_name, return_type, owner, t.line, section, i + 1, close})
				} else if p := previous_token(tokens, i); p >= 0 && tokens[p].kind == .Identifier {
					q := previous_token(tokens, p)
					if q >= 0 && (tokens[q].text == "struct" || tokens[q].text == "class" || tokens[q].text == "namespace" || tokens[q].text == "cbuffer") {
						kind = .Struct
						name = tokens[p].text
					}
				} else if p >= 0 && (tokens[p].text == "namespace" || tokens[p].text == "struct") {
					kind = .Struct
				}
			}
			append(&scopes, Scope{kind, close, name})
			continue
		}
		if t.kind != .Identifier {
			continue
		}
		loop := len(loops) > 0 ? loops[len(loops) - 1].index : -1
		if !inside {
			declaration(u, i, to, section)
			continue
		}
		// Inside a function: loops, calls and local constants.
		switch t.text {
		case "for", "while":
			open := next_token(tokens, i)
			if open < 0 || tokens[open].text != "(" {
				continue
			}
			close := matching(tokens, open)
			if close < 0 {
				continue
			}
			l := Loop{kind = t.text == "for" ? Loop_Kind.For : Loop_Kind.While, function = function, parent = loop, token = i, line = t.line}
			hint(u, i, &l)
			if l.kind == .For {
				parts := [3]int{open + 1, -1, -1}
				depth, part := 0, 0
				for k in open + 1 ..< close {
					x := tokens[k]
					if x.kind != .Punct {
						continue
					}
					switch x.text {
					case "(", "[", "{":
						depth += 1
					case ")", "]", "}":
						depth -= 1
					case ";":
						if depth == 0 && part < 2 {
							part += 1
							parts[part] = k + 1
						}
					}
				}
				if parts[1] < 0 || parts[2] < 0 {
					continue
				}
				l.init = {parts[0], parts[1] - 1}
				l.cond = {parts[1], parts[2] - 1}
				l.step = {parts[2], close}
				l.variable = loop_variable(u, l)
			} else {
				l.cond = {open + 1, close}
			}
			body_start := next_token(tokens, close)
			if body_start < 0 {
				continue
			}
			l.body = {body_start, statement_end(tokens, body_start) + 1}
			// A do-while's while is its end, not a loop of its own.
			if l.kind == .While {
				if p := previous_token(tokens, i); p >= 0 && tokens[p].text == "}" {
					for &other in u.loops {
						if other.kind == .Do && other.body[1] - 1 == p {
							other.cond = l.cond
							l.kind = .Do
						}
					}
					if l.kind == .Do {
						continue
					}
				}
			}
			append(&loops, Open_Loop{len(u.loops), l.body[1] - 1})
			append(&u.loops, l)
			// The header's calls belong to the loop too (a condition that samples).
		case "do":
			body_start := next_token(tokens, i)
			if body_start < 0 {
				continue
			}
			l := Loop{kind = .Do, function = function, parent = loop, token = i, line = t.line}
			hint(u, i, &l)
			l.body = {body_start, statement_end(tokens, body_start) + 1}
			append(&loops, Open_Loop{len(u.loops), l.body[1] - 1})
			append(&u.loops, l)
		case "const", "static":
			constant(u, i, to, section, function)
		case:
			open := next_token(tokens, i)
			if open < 0 || tokens[open].text != "(" || not_a_call(t.text) {
				continue
			}
			close := matching(tokens, open)
			c := Call{name = t.text, token = i, line = t.line, function = function, loop = loop, args = {open + 1, max(close, open + 1)}}
			if p := previous_token(tokens, i); p >= 0 && (tokens[p].text == "." || tokens[p].text == "::") {
				if o := previous_token(tokens, p); o >= 0 {
					if tokens[p].text == "::" {
						c.qualifier = tokens[o].text
					} else {
						c.object = tokens[o].text
						if tokens[o].text == "]" || tokens[o].text == ")" {
							c.object = "?"
						}
					}
				}
			}
			append(&u.calls, c)
		}
	}
}

// Whether `Name(` is a constructor or statement rather than a call.
@(private)
not_a_call :: proc(name: string) -> bool {
	for w in NOT_CALLS {
		if name == w {
			return true
		}
	}
	return is_type_name(name)
}

// HLSL's scalar, vector and matrix types: float, float4, half3x3, uint2, min16float…
is_type_name :: proc(name: string) -> bool {
	bases := [?]string{"float", "half", "double", "int", "uint", "bool", "dword", "min16float", "min10float", "min16int", "min12int", "min16uint", "float16_t", "int16_t", "uint16_t"}
	for b in bases {
		if !strings.has_prefix(name, b) {
			continue
		}
		rest := name[len(b):]
		if rest == "" {
			return true
		}
		if len(rest) == 1 && rest[0] >= '1' && rest[0] <= '4' {
			return true
		}
		if len(rest) == 3 && rest[0] >= '1' && rest[0] <= '4' && rest[1] == 'x' && rest[2] >= '1' && rest[2] <= '4' {
			return true
		}
	}
	return false
}

// The last token of the statement starting at i: a { block }'s `}`, or the
// `;` ending it (a nested if, for or while included).
statement_end :: proc(tokens: []Token, i: int) -> int {
	t := tokens[i]
	if t.text == "{" {
		close := matching(tokens, i)
		return close < 0 ? len(tokens) - 1 : close
	}
	if t.kind == .Identifier && (t.text == "for" || t.text == "while" || t.text == "if") {
		open := next_token(tokens, i)
		if open >= 0 && tokens[open].text == "(" {
			close := matching(tokens, open)
			body := next_token(tokens, close)
			if close >= 0 && body >= 0 {
				end := statement_end(tokens, body)
				if t.text == "if" {
					if e := next_token(tokens, end); e >= 0 && tokens[e].text == "else" {
						if b := next_token(tokens, e); b >= 0 {
							return statement_end(tokens, b)
						}
					}
				}
				return end
			}
		}
	}
	if t.kind == .Identifier && t.text == "do" {
		if body := next_token(tokens, i); body >= 0 {
			end := statement_end(tokens, body)
			// while ( … ) ;
			if w := next_token(tokens, end); w >= 0 && tokens[w].text == "while" {
				if open := next_token(tokens, w); open >= 0 && tokens[open].text == "(" {
					if close := matching(tokens, open); close >= 0 {
						if semi := next_token(tokens, close); semi >= 0 && tokens[semi].text == ";" {
							return semi
						}
					}
				}
			}
			return end
		}
	}
	depth := 0
	for j := i; j < len(tokens); j += 1 {
		x := tokens[j]
		if x.kind != .Punct {
			continue
		}
		switch x.text {
		case "(", "[", "{":
			depth += 1
		case ")", "]", "}":
			depth -= 1
			if depth < 0 {
				return j - 1
			}
		case ";":
			if depth == 0 {
				return j
			}
		}
	}
	return len(tokens) - 1
}

// The [unroll], [loop] or [unroll( N )] attribute right before a loop.
@(private)
hint :: proc(u: ^Unit, keyword: int, l: ^Loop) {
	l.hint_from, l.hint_to = -1, -1
	close := previous_token(u.tokens, keyword)
	if close < 0 || u.tokens[close].text != "]" {
		return
	}
	for k := close - 1; k >= 0 && k > close - 8; k -= 1 {
		if u.tokens[k].text == "[" {
			if k + 1 < close && u.tokens[k + 1].kind == .Identifier {
				name := u.tokens[k + 1].text
				if name == "unroll" || name == "loop" || name == "fastopt" || name == "allow_uav_condition" {
					l.hint, l.hint_from, l.hint_to = name, k, close + 1
				}
			}
			return
		}
	}
}

// The variable a for loop's initializer declares or sets: `int i = 0` or `i = 0`.
@(private)
loop_variable :: proc(u: ^Unit, l: Loop) -> string {
	for k in l.init[0] ..< l.init[1] {
		if u.tokens[k].text == "=" && k > l.init[0] && u.tokens[k - 1].kind == .Identifier {
			return u.tokens[k - 1].text
		}
	}
	return ""
}

// Whether `{` at i opens a function's body: `TYPE NAME ( … ) [: SEMANTIC] {`.
@(private)
function_before :: proc(tokens: []Token, i: int) -> (name, return_type: string, ok: bool) {
	p := previous_token(tokens, i)
	if p < 0 {
		return
	}
	// A semantic: ) : SV_Target0 {
	if tokens[p].kind == .Identifier {
		colon := previous_token(tokens, p)
		if colon < 0 || tokens[colon].text != ":" {
			return
		}
		p = previous_token(tokens, colon)
		if p < 0 {
			return
		}
	}
	if tokens[p].text != ")" {
		return
	}
	depth := 0
	open := -1
	for k := p; k >= 0; k -= 1 {
		if tokens[k].kind != .Punct {
			continue
		}
		if tokens[k].text == ")" {
			depth += 1
		} else if tokens[k].text == "(" {
			depth -= 1
			if depth == 0 {
				open = k
				break
			}
		}
	}
	if open < 0 {
		return
	}
	n := previous_token(tokens, open)
	if n < 0 || tokens[n].kind != .Identifier || not_a_call(tokens[n].text) {
		return
	}
	name = tokens[n].text
	if r := previous_token(tokens, n); r >= 0 && (tokens[r].kind == .Identifier || tokens[r].text == ">" || tokens[r].text == "]") {
		return_type = tokens[r].text
	}
	return name, return_type, true
}

// A declaration at a section's or struct's level, starting at token i:
// combos, static constants and attributes.
@(private)
declaration :: proc(u: ^Unit, i, to: int, section: string) {
	tokens := u.tokens
	t := tokens[i]
	// Only a statement's first token starts one.
	if p := previous_token(tokens, i); p >= 0 && !(tokens[p].text == ";" || tokens[p].text == "}" || tokens[p].text == "{") {
		return
	}
	switch t.text {
	case "Feature", "StaticCombo", "DynamicCombo":
		open := next_token(tokens, i)
		if open < 0 || tokens[open].text != "(" {
			return
		}
		close := matching(tokens, open)
		if close < 0 {
			return
		}
		args := split_arguments(u, open + 1, close)
		if len(args) < 2 {
			return
		}
		c := Combo{name = text_of(u, args[0][0], args[0][1]), section = section, line = t.line, start = t.start}
		c.kind = t.text == "Feature" ? Combo_Kind.Feature : t.text == "StaticCombo" ? Combo_Kind.Static : Combo_Kind.Dynamic
		end := close
		if semi := next_token(tokens, close); semi >= 0 && tokens[semi].text == ";" {
			end = semi
		}
		c.end = tokens[end].start + 1
		second := text_of(u, args[1][0], args[1][1])
		if low, high, ok := range_of(u, args[1]); ok {
			c.low, c.high = low, high
		} else if strings.has_prefix(second, "F_") {
			c.feature = second
			c.low, c.high = 0, 1
			for f in u.combos {
				if f.kind == .Feature && f.name == second {
					c.low, c.high = f.low, f.high
				}
			}
		}
		append(&u.combos, c)
	case "static", "const":
		constant(u, i, to, section, -1)
	case:
		attribute_var(u, i, to, section)
	}
}

// The arguments of a call, split at its top-level commas.
split_arguments :: proc(u: ^Unit, from, to: int) -> [][2]int {
	args := make([dynamic][2]int, context.temp_allocator)
	depth, start := 0, from
	for k in from ..< to {
		x := u.tokens[k]
		if x.kind != .Punct {
			continue
		}
		switch x.text {
		case "(", "[", "{":
			depth += 1
		case ")", "]", "}":
			depth -= 1
		case ",":
			if depth == 0 {
				append(&args, [2]int{start, k})
				start = k + 1
			}
		}
	}
	if start < to {
		append(&args, [2]int{start, to})
	}
	return args[:]
}

// A VFX range: LOW .. HIGH, optionally followed by value names.
@(private)
range_of :: proc(u: ^Unit, arg: [2]int) -> (low, high: int, ok: bool) {
	if arg[1] - arg[0] < 3 {
		return
	}
	a, dots, b := u.tokens[arg[0]], u.tokens[arg[0] + 1], u.tokens[arg[0] + 2]
	if a.kind != .Number || dots.text != ".." || b.kind != .Number {
		return
	}
	low, ok = parse_int(a.text)
	if !ok {
		return
	}
	high, ok = parse_int(b.text)
	return
}

// An integer literal: decimal or hex, with an optional u, l or h suffix.
parse_int :: proc(text: string) -> (value: int, ok: bool) {
	s := text
	for len(s) > 0 && (s[len(s) - 1] == 'u' || s[len(s) - 1] == 'U' || s[len(s) - 1] == 'l' || s[len(s) - 1] == 'L') {
		s = s[:len(s) - 1]
	}
	if len(s) == 0 {
		return
	}
	base := 10
	if len(s) > 2 && s[0] == '0' && (s[1] == 'x' || s[1] == 'X') {
		base, s = 16, s[2:]
	}
	for c in transmute([]u8)s {
		d := 0
		switch {
		case c >= '0' && c <= '9':
			d = int(c - '0')
		case base == 16 && c >= 'a' && c <= 'f':
			d = int(c - 'a') + 10
		case base == 16 && c >= 'A' && c <= 'F':
			d = int(c - 'A') + 10
		case:
			return 0, false
		}
		value = value * base + d
	}
	return value, true
}

// A number literal as a float: 16, 16.0, 16.f, .5, 1e3.
parse_number :: proc(text: string) -> (value: f64, ok: bool) {
	if v, is_int := parse_int(text); is_int {
		return f64(v), true
	}
	s := text
	for len(s) > 0 && (s[len(s) - 1] == 'f' || s[len(s) - 1] == 'F' || s[len(s) - 1] == 'h' || s[len(s) - 1] == 'H') {
		s = s[:len(s) - 1]
	}
	mantissa, exponent, scale := 0.0, 0, 0
	seen_dot, digits := false, 0
	k := 0
	for ; k < len(s); k += 1 {
		c := s[k]
		if c >= '0' && c <= '9' {
			mantissa = mantissa * 10 + f64(c - '0')
			digits += 1
			if seen_dot {
				scale -= 1
			}
		} else if c == '.' && !seen_dot {
			seen_dot = true
		} else {
			break
		}
	}
	if digits == 0 {
		return
	}
	if k < len(s) {
		if s[k] != 'e' && s[k] != 'E' {
			return
		}
		k += 1
		sign := 1
		if k < len(s) && (s[k] == '-' || s[k] == '+') {
			sign = s[k] == '-' ? -1 : 1
			k += 1
		}
		e, e_ok := parse_int(s[k:])
		if !e_ok {
			return
		}
		exponent = sign * e
	}
	value = mantissa
	for p := scale + exponent; p != 0; {
		if p > 0 {
			value *= 10
			p -= 1
		} else {
			value /= 10
			p += 1
		}
	}
	return value, true
}

// static const TYPE NAME = VALUE; (or const without static) at token i.
@(private)
constant :: proc(u: ^Unit, i, to: int, section: string, function: int) {
	tokens := u.tokens
	k := i
	for k < to && (tokens[k].text == "static" || tokens[k].text == "const" || tokens[k].text == "uniform") {
		k += 1
	}
	if k == i || k + 2 >= to || tokens[k].kind != .Identifier || tokens[k + 1].kind != .Identifier || tokens[k + 2].text != "=" {
		return
	}
	// Only const declarations: `static float x = 1;` can change.
	is_const := false
	for j in i ..< k {
		is_const ||= tokens[j].text == "const"
	}
	if !is_const {
		return
	}
	semi := statement_end(tokens, k + 2)
	if semi <= k + 3 || tokens[semi].text != ";" {
		return
	}
	value := text_of(u, k + 3, semi)
	start := tokens[k + 3].start
	append(&u.constants, Constant{tokens[k + 1].text, tokens[k].text, value, tokens[k + 1].line, section, function, start, start + len(value)})
}

// TYPE NAME < … Attribute( "Key" ); … Default( V ); … >; at token i.
@(private)
attribute_var :: proc(u: ^Unit, i, to: int, section: string) {
	tokens := u.tokens
	if i + 3 >= to || tokens[i + 1].kind != .Identifier || tokens[i + 2].text != "<" {
		return
	}
	a := Attribute_Var{name = tokens[i + 1].text, type = tokens[i].text, line = tokens[i].line, section = section}
	for k := i + 3; k < to; k += 1 {
		x := tokens[k]
		if x.text == ">" {
			if n := next_token(tokens, k); n >= 0 && tokens[n].text == ";" {
				break
			}
		}
		if x.text == ";" && k + 1 < to && tokens[k + 1].text == ";" {
			break
		}
		if x.kind != .Identifier || k + 2 >= to || tokens[k + 1].text != "(" {
			continue
		}
		close := matching(tokens, k + 1)
		if close < 0 {
			break
		}
		switch x.text {
		case "Attribute":
			a.key = strings.trim(text_of(u, k + 2, close), "\" ")
		case "Default", "Default1":
			a.default_value = strings.trim_space(text_of(u, k + 2, close))
		}
		k = close
	}
	if a.key != "" || a.default_value != "" {
		append(&u.attributes, a)
	}
}
