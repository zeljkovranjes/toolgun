// JSON documents that keep their object members in the order they were read, so
// a file can be changed and written back without reordering it.
package jsondoc

import "core:strings"

// A JSON value. nil is JSON's null.
Value :: union {
	bool,
	Number,
	string,
	Array,
	Object,
}

// A number as it was written, so it is written back unchanged.
Number :: distinct string

Array :: [dynamic]Value

Object :: [dynamic]Member

Member :: struct {
	key:   string,
	value: Value,
}

// The value of an object's member, matching the key without regard to case as
// the engine's reader does. When several members match, the last one counts, as
// it is the one the engine keeps.
get :: proc(object: Object, key: string) -> (value: Value, found: bool) {
	for member in object {
		if strings.equal_fold(member.key, key) {
			value, found = member.value, true
		}
	}
	return
}

// Sets the member with exactly this key, in place when it exists and at the end
// otherwise.
set :: proc(object: ^Object, key: string, value: Value) {
	for &member in object {
		if member.key == key {
			member.value = value
			return
		}
	}
	append(object, Member{key, value})
}

// Removes the member with exactly this key. Reports whether there was one.
remove :: proc(object: ^Object, key: string) -> bool {
	for member, i in object {
		if member.key == key {
			ordered_remove(object, i)
			return true
		}
	}
	return false
}

// A deep copy of a value.
clone :: proc(value: Value, allocator := context.allocator) -> Value {
	context.allocator = allocator
	switch v in value {
	case nil, bool:
		return v
	case Number:
		return Number(strings.clone(string(v)))
	case string:
		return strings.clone(v)
	case Array:
		array := make(Array, 0, len(v))
		for item in v {
			append(&array, clone(item))
		}
		return array
	case Object:
		object := make(Object, 0, len(v))
		for member in v {
			append(&object, Member{strings.clone(member.key), clone(member.value)})
		}
		return object
	}
	return nil
}
