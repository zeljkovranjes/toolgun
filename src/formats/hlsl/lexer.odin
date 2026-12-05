// HLSL as s&box writes it: the VFX wrapper of a .shader (HEADER, FEATURES,
// MODES, COMMON, VS, PS, CS) and its includes (.hlsl, .fxc). A tokenizer that
// keeps each token's place in the source, and a parser for what decides a
// shader's cost: sections, combos, attributes, macros, constants, functions,
// their loops, calls and texture reads, and the #if regions features guard.
package hlsl

Token_Kind :: enum u8 {
	Identifier,
	Number,
	String,
	Punct,
	// A whole preprocessor line (#define, #if, #include…), with its
	// continuation lines.
	Directive,
}

Token :: struct {
	kind:  Token_Kind,
	// A slice of the source.
	text:  string,
	// Byte offset of the first character, and its line from 1.
	start: int,
	line:  int,
}

// The operators of two and three characters, longest first so `<<=` is not
// read as `<<` and `=`. `..` is the VFX ranges' (0..3).
@(private)
OPERATORS := [?]string{"<<=", ">>=", "::", "..", "->", "++", "--", "+=", "-=", "*=", "/=", "%=", "&=", "|=", "^=", "==", "!=", "<=", ">=", "&&", "||", "<<", ">>"}

// The tokens of source, comments left out.
tokenize :: proc(source: string, allocator := context.allocator) -> []Token {
	tokens := make([dynamic]Token, 0, len(source) / 4 + 16, allocator)
	i, line := 0, 1
	// Whether only spaces stand between the line's start and i: a # there
	// starts a directive.
	line_start := true
	n := len(source)
	for i < n {
		c := source[i]
		switch {
		case c == '\n':
			line += 1
			line_start = true
			i += 1
		case c == ' ' || c == '\t' || c == '\r' || c == '\f' || c == '\v':
			i += 1
		case c == '/' && i + 1 < n && source[i + 1] == '/':
			for i < n && source[i] != '\n' {
				i += 1
			}
		case c == '/' && i + 1 < n && source[i + 1] == '*':
			i += 2
			for i < n && !(source[i] == '*' && i + 1 < n && source[i + 1] == '/') {
				if source[i] == '\n' {
					line += 1
				}
				i += 1
			}
			i = min(i + 2, n)
		case c == '#' && line_start:
			start, first := i, line
			for i < n && source[i] != '\n' {
				// A backslash at the end of a line joins the next one.
				if source[i] == '\\' {
					j := i + 1
					for j < n && (source[j] == ' ' || source[j] == '\t' || source[j] == '\r') {
						j += 1
					}
					if j < n && source[j] == '\n' {
						line += 1
						i = j + 1
						continue
					}
				}
				// A block comment can run past the line's end.
				if source[i] == '/' && i + 1 < n && source[i + 1] == '*' {
					i += 2
					for i < n && !(source[i] == '*' && i + 1 < n && source[i + 1] == '/') {
						if source[i] == '\n' {
							line += 1
						}
						i += 1
					}
					i = min(i + 2, n)
					continue
				}
				i += 1
			}
			end := i
			for end > start && (source[end - 1] == '\r' || source[end - 1] == ' ' || source[end - 1] == '\t') {
				end -= 1
			}
			append(&tokens, Token{.Directive, source[start:end], start, first})
		case is_ident_start(c):
			start := i
			for i < n && is_ident_char(source[i]) {
				i += 1
			}
			append(&tokens, Token{.Identifier, source[start:i], start, line})
			line_start = false
		case is_digit(c) || (c == '.' && i + 1 < n && is_digit(source[i + 1])):
			start := i
			for i < n {
				d := source[i]
				if is_ident_char(d) {
					// An exponent's sign belongs to the number: 1e-3.
					if (d == 'e' || d == 'E') && i + 1 < n && (source[i + 1] == '-' || source[i + 1] == '+') && !(i > start + 1 && (source[start + 1] == 'x' || source[start + 1] == 'X')) {
						i += 2
						continue
					}
					i += 1
				} else if d == '.' && !(i + 1 < n && source[i + 1] == '.') {
					i += 1
				} else {
					break
				}
			}
			append(&tokens, Token{.Number, source[start:i], start, line})
			line_start = false
		case c == '"':
			start := i
			i += 1
			for i < n && source[i] != '"' && source[i] != '\n' {
				if source[i] == '\\' {
					i += 1
				}
				i += 1
			}
			i = min(i + 1, n)
			append(&tokens, Token{.String, source[start:i], start, line})
			line_start = false
		case:
			length := 1
			for op in OPERATORS {
				if i + len(op) <= n && source[i:][:len(op)] == op {
					length = len(op)
					break
				}
			}
			append(&tokens, Token{.Punct, source[i:][:length], i, line})
			i += length
			line_start = false
		}
	}
	return tokens[:]
}

is_ident_start :: proc(c: u8) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_'
}

is_ident_char :: proc(c: u8) -> bool {
	return is_ident_start(c) || is_digit(c)
}

is_digit :: proc(c: u8) -> bool {
	return c >= '0' && c <= '9'
}
