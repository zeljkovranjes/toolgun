package jsondoc

import "core:encoding/json"
import "core:fmt"
import "core:strings"

// Reads a JSON document the way the engine's reader does: strict JSON in which
// comments are skipped. On failure, error names the line and column.
parse :: proc(text: string, allocator := context.allocator) -> (value: Value, error: string, ok: bool) {
	context.allocator = allocator

	// The JSON5 tokenizer skips comments; everything else JSON5 adds is refused below.
	r := Reader{tokenizer = json.make_tokenizer(text, .JSON5)}
	if next(&r) {
		if value, ok = read_value(&r); ok && r.token.kind != .EOF {
			ok = fail(&r, "unexpected %s after the document", describe(r.token))
		}
	}
	return value, r.error, ok
}

@(private = "file")
Reader :: struct {
	tokenizer: json.Tokenizer,
	token:     json.Token,
	error:     string,
}

@(private = "file")
next :: proc(r: ^Reader) -> bool {
	token, err := json.get_token(&r.tokenizer)
	r.token = token
	if token.kind == .EOF {
		return true
	}
	if err != nil || token.kind == .Invalid {
		return fail(r, "unexpected %s", describe(token))
	}
	return true
}

@(private = "file")
fail :: proc(r: ^Reader, format: string, args: ..any) -> bool {
	message := fmt.tprintf(format, ..args)
	r.error = fmt.aprintf("line %d, column %d: %s", r.token.line, r.token.column, message)
	return false
}

@(private = "file")
describe :: proc(token: json.Token) -> string {
	if token.kind == .EOF {
		return "end of file"
	}
	if token.text == "" {
		return "character"
	}
	return fmt.tprintf("'%s'", token.text)
}

@(private = "file")
read_value :: proc(r: ^Reader) -> (value: Value, ok: bool) {
	token := r.token
	#partial switch token.kind {
	case .Null:
		value = nil
	case .True:
		value = true
	case .False:
		value = false
	case .Integer, .Float:
		if !is_number(token.text) {
			return nil, fail(r, "%s is not a JSON number", token.text)
		}
		value = Number(strings.clone(token.text))
	case .String:
		value = read_string(r) or_return
	case .Open_Brace:
		return read_object(r)
	case .Open_Bracket:
		return read_array(r)
	case:
		return nil, fail(r, "expected a value, found %s", describe(token))
	}
	return value, next(r)
}

@(private = "file")
read_string :: proc(r: ^Reader) -> (value: string, ok: bool) {
	if r.token.text[0] != '"' {
		return "", fail(r, "strings must be in double quotes")
	}
	text, err := json.unquote_string(r.token, .JSON)
	if err != nil {
		return "", fail(r, "invalid string %s", r.token.text)
	}
	return text, true
}

@(private = "file")
read_object :: proc(r: ^Reader) -> (value: Value, ok: bool) {
	object: Object
	next(r) or_return
	if r.token.kind == .Close_Brace {
		return object, next(r)
	}
	for {
		if r.token.kind != .String {
			return nil, fail(r, "expected a property name in double quotes, found %s", describe(r.token))
		}
		key := read_string(r) or_return
		next(r) or_return
		if r.token.kind != .Colon {
			return nil, fail(r, "expected ':' after \"%s\"", key)
		}
		next(r) or_return
		member := read_value(r) or_return
		append(&object, Member{key, member})

		#partial switch r.token.kind {
		case .Comma:
			next(r) or_return
			if r.token.kind == .Close_Brace {
				return nil, fail(r, "trailing comma before '}'")
			}
		case .Close_Brace:
			return object, next(r)
		case:
			return nil, fail(r, "expected ',' or '}', found %s", describe(r.token))
		}
	}
}

@(private = "file")
read_array :: proc(r: ^Reader) -> (value: Value, ok: bool) {
	array: Array
	next(r) or_return
	if r.token.kind == .Close_Bracket {
		return array, next(r)
	}
	for {
		item := read_value(r) or_return
		append(&array, item)

		#partial switch r.token.kind {
		case .Comma:
			next(r) or_return
			if r.token.kind == .Close_Bracket {
				return nil, fail(r, "trailing comma before ']'")
			}
		case .Close_Bracket:
			return array, next(r)
		case:
			return nil, fail(r, "expected ',' or ']', found %s", describe(r.token))
		}
	}
}

// Whether text is a number in JSON's grammar: no hexadecimal, no leading plus,
// no bare decimal point.
@(private = "file")
is_number :: proc(text: string) -> bool {
	i := 0
	digits :: proc(text: string, i: ^int) -> bool {
		start := i^
		for i^ < len(text) && text[i^] >= '0' && text[i^] <= '9' {
			i^ += 1
		}
		return i^ > start
	}

	if i < len(text) && text[i] == '-' {
		i += 1
	}
	if i < len(text) && text[i] == '0' {
		i += 1
	} else if !digits(text, &i) {
		return false
	}
	if i < len(text) && text[i] == '.' {
		i += 1
		digits(text, &i) or_return
	}
	if i < len(text) && (text[i] == 'e' || text[i] == 'E') {
		i += 1
		if i < len(text) && (text[i] == '+' || text[i] == '-') {
			i += 1
		}
		digits(text, &i) or_return
	}
	return i == len(text)
}
