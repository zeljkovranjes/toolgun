// Valve DMX files: KeyValues2 text and binary (encodings 1 to 9, as Source and
// s&box ship them). Reads the joint tree and skinned meshes of a DmeModel, and
// the DmeChannelsClip animations of an animation file, sampled per bone.
package dmx

import "core:fmt"
import "core:math/linalg"
import "core:mem"
import "core:strconv"
import "core:strings"

import "../model"

// An attribute's value: numbers flattened (a vector3 array is 3 floats per
// item; time in seconds; bool, uint8 and color as ints), element references
// resolved. Values the reader has no use for (binary blobs, uint64, object
// ids) are nil.
@(private)
Value :: union {
	string,
	[]string,
	[]f32,
	[]i32,
	^Element,
	[]^Element,
}

@(private)
Attribute :: struct {
	name:  string,
	value: Value,
}

@(private)
Element :: struct {
	type:       string,
	name:       string,
	// KeyValues2 only: the id references name it by.
	id:         string,
	attributes: []Attribute,
	// Binary, root only: the prefix element's attributes.
	prefix:     []Attribute,
}

// The skeleton, meshes and clip list of a DMX model or animation file.
read :: proc(data: []byte, allocator := context.allocator) -> (scene: model.Scene, error: string) {
	root: ^Element
	if root, error = parse(data); error != "" {
		return
	}
	context.allocator = allocator
	m := resolve_model(root)
	if m == nil {
		return {}, "DMX: no model or skeleton"
	}
	b := build_skeleton(root, m)
	scene.skeleton = b.skeleton
	meshes := make([dynamic]model.Mesh)
	materials := make([dynamic]model.Material)
	joints := elements_of(get(m, "jointList"))
	joint_bone := make([]int, len(joints), context.temp_allocator)
	for j, i in joints {
		joint_bone[i] = b.bone_of[j] or_else -1
	}
	for shape in b.shapes {
		if mesh, ok := read_mesh(shape, joint_bone, &materials); ok {
			append(&meshes, mesh)
		}
	}
	scene.meshes = meshes[:]
	scene.materials = materials[:]
	animations := clip_elements(root)
	scene.clips = make([]model.Clip_Info, len(animations))
	for a, i in animations {
		timing := clip_timing(root, a)
		scene.clips[i] = {
			name   = strings.clone(a.name),
			frames = timing.frames,
			fps    = timing.fps,
		}
	}
	return
}

// Every string value in a DMX (a map's materials, models and prefabs among
// them), cloned with allocator; each element is visited once.
string_values :: proc(data: []byte, allocator := context.allocator) -> (values: []string, error: string) {
	root: ^Element
	root, error = parse(data)
	if error != "" {
		return
	}
	seen := make(map[^Element]bool, 1024, context.temp_allocator)
	stack := make([dynamic]^Element, 0, 1024, context.temp_allocator)
	out := make([dynamic]string, allocator)
	append(&stack, root)
	for len(stack) > 0 {
		e := pop(&stack)
		if e == nil || seen[e] {
			continue
		}
		seen[e] = true
		for list in ([2][]Attribute{e.prefix, e.attributes}) {
			for a in list {
				switch v in a.value {
				case string:
					if v != "" {
						append(&out, strings.clone(v, allocator))
					}
				case []string:
					for s in v {
						if s != "" {
							append(&out, strings.clone(s, allocator))
						}
					}
				case ^Element:
					append(&stack, v)
				case []^Element:
					append(&stack, ..v)
				case []f32, []i32:
				}
			}
		}
	}
	return out[:], ""
}

// The clips of a DMX file without its meshes: names, frames and rates.
read_clip_infos :: proc(data: []byte, allocator := context.allocator) -> (clips: []model.Clip_Info, error: string) {
	root: ^Element
	if root, error = parse(data); error != "" {
		return
	}
	animations := clip_elements(root)
	clips = make([]model.Clip_Info, len(animations), allocator)
	for a, i in animations {
		timing := clip_timing(root, a)
		clips[i] = {
			name   = strings.clone(a.name, allocator),
			frames = timing.frames,
			fps    = timing.fps,
		}
	}
	return
}

// One DmeChannelsClip sampled at its frame rate onto the file's own skeleton:
// each bone's position and orientation channels, bones without channels at rest.
read_clip :: proc(data: []byte, index: int, allocator := context.allocator) -> (clip: model.Clip, skeleton: model.Skeleton, error: string) {
	takes: Takes
	if takes, error = open_takes(data); error != "" {
		return
	}
	return read_take(takes, index, allocator)
}

// A file parsed once for as many of its animations as are wanted.
Takes :: struct {
	root: ^Element,
}

// The tree is in the temp allocator.
open_takes :: proc(data: []byte) -> (takes: Takes, error: string) {
	takes.root, error = parse(data)
	return
}

// read_clip of a file that is open.
read_take :: proc(takes: Takes, index: int, allocator := context.allocator) -> (clip: model.Clip, skeleton: model.Skeleton, error: string) {
	root := takes.root
	animations := clip_elements(root)
	if index < 0 || index >= len(animations) {
		return {}, {}, "DMX: no such animation"
	}
	m := resolve_model(root)
	if m == nil {
		return {}, {}, "DMX: no skeleton"
	}
	context.allocator = allocator
	b := build_skeleton(root, m)
	skeleton = b.skeleton
	a := animations[index]
	timing := clip_timing(root, a)
	n := len(skeleton.bones)
	frames := max(timing.frames, 1)
	clip = {
		name         = strings.clone(a.name),
		fps          = timing.fps,
		frames       = frames,
		bone_count   = n,
		translations = make([][3]f32, frames * n),
		rotations    = make([]quaternion128, frames * n),
		scales       = make([][3]f32, frames * n),
	}
	for f in 0 ..< frames {
		for bone, i in skeleton.bones {
			o := f * n + i
			clip.translations[o], clip.rotations[o], clip.scales[o] = bone.rest.translation, bone.rest.rotation, bone.rest.scale
		}
	}
	// Media time of frame f: the exported range's start, carried into the
	// clip's own time by its time frame, plus f frames.
	step := timing.scale / timing.fps
	for channel in elements_of(get(a, "channels")) {
		target := element_of(get(channel, "toElement"))
		bone, moved := b.bone_of_transform[target]
		if !moved {
			continue
		}
		attribute := text_of(channel, "toAttribute")
		width := 0
		switch attribute {
		case "position":
			width = 3
		case "orientation":
			width = 4
		case:
			continue
		}
		log := element_of(get(channel, "log"))
		times, values: []f32
		if layers := elements_of(get(log, "layers")); len(layers) > 0 {
			times = floats_of(get(layers[0], "times"))
			values = floats_of(get(layers[0], "values"))
		}
		if len(values) < len(times) * width {
			times = times[:len(values) / width]
		}
		if len(times) == 0 {
			fallback := floats_of(get(log, "defaultvalue"))
			if !bool_of(get(log, "usedefaultvalue")) || len(fallback) < width {
				continue
			}
			zero := [1]f32{0}
			times, values = zero[:], fallback[:width]
		}
		k := 0
		for f in 0 ..< frames {
			t := timing.start + f32(f) * step
			for k + 1 < len(times) && times[k + 1] <= t {
				k += 1
			}
			// Keys k and k+1 around t; hold the ends.
			next := min(k + 1, len(times) - 1)
			s: f32 = 0
			if next != k && t > times[k] {
				s = clamp((t - times[k]) / max(times[next] - times[k], 1e-6), 0, 1)
			}
			from := values[k * width:][:width]
			to := values[next * width:][:width]
			o := f * n + bone
			if width == 3 {
				clip.translations[o] = linalg.lerp([3]f32{from[0], from[1], from[2]}, [3]f32{to[0], to[1], to[2]}, s)
			} else {
				q0 := quaternion(x = from[0], y = from[1], z = from[2], w = from[3])
				q1 := quaternion(x = to[0], y = to[1], z = to[2], w = to[3])
				clip.rotations[o] = linalg.quaternion_slerp(q0, q1, s)
			}
		}
	}
	return
}

// ---- the element tree -----------------------------------------------------------

// Parses a DMX into its element tree in the temp allocator; the root is the
// first element.
@(private)
parse :: proc(data: []byte) -> (root: ^Element, error: string) {
	context.allocator = context.temp_allocator
	head := string(data[:min(len(data), 256)])
	close := strings.index(head, "-->")
	if !strings.has_prefix(head, "<!-- dmx") || close < 0 {
		return nil, "DMX: no <!-- dmx encoding ... --> header"
	}
	fields := strings.fields(head[:close])
	if len(fields) < 5 || fields[2] != "encoding" {
		return nil, "DMX: unreadable header"
	}
	encoding := fields[3]
	version, _ := strconv.parse_int(fields[4])
	switch encoding {
	case "binary":
		at := strings.index_byte(string(data[close:]), 0)
		if at < 0 {
			return nil, "DMX: binary header not ended"
		}
		return parse_binary(data, close + at + 1, version)
	case "keyvalues2", "keyvalues2_noids", "keyvalues2_flat":
		return parse_text(string(data), close + 3)
	}
	return nil, strings.concatenate({"DMX: encoding ", encoding, " is not read"})
}

// Kinds of attribute, whatever number a binary version gives them.
@(private)
Kind :: enum u8 {
	None,
	Element,
	Int,
	Float,
	Bool,
	String,
	Binary,
	Time,
	Color,
	Vector2,
	Vector3,
	Vector4,
	Angle,
	Quaternion,
	Matrix,
	UInt64,
	UInt8,
	Object_Id,
}

@(private)
Binary :: struct {
	data:       []byte,
	at:         int,
	ok:         bool,
	version:    int,
	// The string table; empty in version 1, which writes strings inline.
	strings:    []string,
	// Table indices are 16-bit before version 5.
	wide_index: bool,
	elements:   []Element,
}

// Binary DMX: an optional prefix element (version 6 on), the string table,
// element headers (type, name, GUID), then each element's attributes.
@(private)
parse_binary :: proc(data: []byte, at: int, version: int) -> (root: ^Element, error: string) {
	if version < 1 || version > 9 {
		return nil, "DMX: unknown binary version"
	}
	b := Binary {
		data       = data,
		at         = at,
		ok         = true,
		version    = version,
		wide_index = version >= 5,
	}
	// The prefix element's attributes (a map's thumbnail and asset list).
	prefix: [dynamic]Attribute
	if version >= 6 {
		prefixes := read_count(&b)
		for _ in 0 ..< prefixes {
			append(&prefix, ..read_attributes(&b, true))
		}
	}
	if version >= 2 {
		count := version >= 4 ? read_count(&b) : int(read_i16(&b))
		if count < 0 || count > len(data) {
			return nil, "DMX: bad string table"
		}
		b.strings = make([]string, count)
		for &s in b.strings {
			s = read_inline(&b)
		}
	}
	count := read_count(&b)
	b.elements = make([]Element, count)
	for &e in b.elements {
		e.type = read_string(&b)
		e.name = version >= 4 ? read_string(&b) : read_inline(&b)
		// Versions 6 to 8 write two names; the second is the element's.
		if version >= 6 && version < 9 {
			if second := read_string(&b); second != "" {
				e.name = second
			}
		}
		take(&b, 16)
	}
	for &e in b.elements {
		e.attributes = read_attributes(&b, false)
	}
	if !b.ok || len(b.elements) == 0 {
		return nil, "DMX: truncated or unreadable binary"
	}
	b.elements[0].prefix = prefix[:]
	return &b.elements[0], ""
}

@(private)
read_attributes :: proc(b: ^Binary, inline: bool) -> []Attribute {
	count := read_count(b)
	attributes := make([]Attribute, count)
	for &a in attributes {
		a.name = inline ? read_inline(b) : read_string(b)
		code := int(read_u8(b))
		kind, array := kind_of(b.version, code)
		a.value = read_value(b, kind, array, inline)
		if !b.ok {
			return attributes
		}
	}
	return attributes
}

// The kind a binary type number stands for in a version, and whether it is an array.
@(private)
kind_of :: proc(version, code: int) -> (kind: Kind, array: bool) {
	base := code
	if version >= 9 {
		array = code >= 32
		base = array ? code - 32 : code
		return base <= int(Kind.UInt8) ? Kind(base) : .None, array
	}
	array = code >= 15
	base = array ? code - 14 : code
	if base > int(Kind.Matrix) {
		return .None, array
	}
	if base == int(Kind.Time) && version < 3 {
		return .Object_Id, array
	}
	return Kind(base), array
}

@(private)
read_value :: proc(b: ^Binary, kind: Kind, array, inline: bool) -> Value {
	count := array ? read_count(b) : 1
	switch kind {
	case .None:
		b.ok = false
	case .Element:
		if !array {
			return element_at(b, int(read_i32(b)))
		}
		list := make([]^Element, count)
		for &e in list {
			e = element_at(b, int(read_i32(b)))
		}
		return list
	case .Int:
		return read_ints(b, count, 4)
	case .Bool, .UInt8:
		return read_ints(b, count, 1)
	case .Color:
		return read_ints(b, count * 4, 1)
	case .Float:
		return read_floats(b, count)
	case .Vector2:
		return read_floats(b, count * 2)
	case .Vector3, .Angle:
		return read_floats(b, count * 3)
	case .Vector4, .Quaternion:
		return read_floats(b, count * 4)
	case .Matrix:
		return read_floats(b, count * 16)
	case .Time:
		// Ten-thousandths of a second.
		ticks := read_ints(b, count, 4)
		seconds := make([]f32, len(ticks))
		for t, i in ticks {
			seconds[i] = f32(t) / 10000
		}
		return seconds
	case .String:
		if !array {
			// One string sits in the table from version 4; arrays are inline.
			return b.version >= 4 && !inline ? read_string(b) : read_inline(b)
		}
		list := make([]string, count)
		for &s in list {
			s = read_inline(b)
		}
		return list
	case .Binary:
		for _ in 0 ..< count {
			take(b, read_count(b))
		}
	case .UInt64:
		take(b, count * 8)
	case .Object_Id:
		take(b, count * 16)
	}
	return nil
}

// An element by its index; -1 is none, -2 a stub in another file (its GUID follows).
@(private)
element_at :: proc(b: ^Binary, index: int) -> ^Element {
	if index == -2 {
		read_inline(b)
	}
	return &b.elements[index] if index >= 0 && index < len(b.elements) else nil
}

@(private)
take :: proc(b: ^Binary, n: int) -> []byte {
	if n < 0 || n > len(b.data) - b.at {
		b.ok = false
		b.at = len(b.data)
		return nil
	}
	s := b.data[b.at:][:n]
	b.at += n
	return s
}

@(private)
read_u8 :: proc(b: ^Binary) -> u8 {
	s := take(b, 1)
	return s[0] if s != nil else 0
}

@(private)
read_i16 :: proc(b: ^Binary) -> i16 {
	v: i16
	if s := take(b, 2); s != nil {
		mem.copy(&v, raw_data(s), 2)
	}
	return v
}

@(private)
read_i32 :: proc(b: ^Binary) -> i32 {
	v: i32
	if s := take(b, 4); s != nil {
		mem.copy(&v, raw_data(s), 4)
	}
	return v
}

// A count, refused when it is larger than the bytes left could hold.
@(private)
read_count :: proc(b: ^Binary) -> int {
	n := int(read_i32(b))
	if n < 0 || n > len(b.data) - b.at {
		b.ok = false
		b.at = len(b.data)
		return 0
	}
	return n
}

@(private)
read_inline :: proc(b: ^Binary) -> string {
	end := strings.index_byte(string(b.data[b.at:]), 0)
	if end < 0 {
		b.ok = false
		b.at = len(b.data)
		return ""
	}
	s := string(b.data[b.at:][:end])
	b.at += end + 1
	return s
}

@(private)
read_string :: proc(b: ^Binary) -> string {
	if b.version < 2 {
		return read_inline(b)
	}
	index := b.wide_index ? int(read_i32(b)) : int(read_i16(b))
	return b.strings[index] if index >= 0 && index < len(b.strings) else ""
}

@(private)
read_floats :: proc(b: ^Binary, n: int) -> []f32 {
	bytes := take(b, n * 4)
	if bytes == nil {
		return nil
	}
	out := make([]f32, n)
	mem.copy(raw_data(out), raw_data(bytes), len(bytes))
	return out
}

@(private)
read_ints :: proc(b: ^Binary, n, size: int) -> []i32 {
	bytes := take(b, n * size)
	if bytes == nil {
		return nil
	}
	out := make([]i32, n)
	if size == 4 {
		mem.copy(raw_data(out), raw_data(bytes), len(bytes))
	} else {
		for v, i in bytes {
			out[i] = i32(v)
		}
	}
	return out
}

// ---- KeyValues2 text ----------------------------------------------------------

@(private)
REFERENCE :: "\x00reference"

@(private)
Text :: struct {
	text:     string,
	at:       int,
	by_id:    map[string]^Element,
	elements: [dynamic]^Element,
}

@(private)
parse_text :: proc(text: string, at: int) -> (root: ^Element, error: string) {
	r := Text {
		text     = text,
		at       = at,
		by_id    = make(map[string]^Element, 256),
		elements = make([dynamic]^Element, 0, 256),
	}
	roots := make([dynamic]^Element)
	for {
		type, ok := token(&r)
		if !ok {
			break
		}
		append(&roots, read_element(&r, type))
	}
	if len(roots) == 0 {
		return nil, "DMX: no elements"
	}
	// References by id, now that every element is known.
	for e in r.elements {
		for &a in e.attributes {
			#partial switch v in a.value {
			case ^Element:
				if v != nil && v.type == REFERENCE {
					a.value = r.by_id[v.id]
				}
			case []^Element:
				for &item in v {
					if item != nil && item.type == REFERENCE {
						item = r.by_id[item.id]
					}
				}
			}
		}
	}
	return roots[0], ""
}

// The next quoted string or bracket; ok false at the end.
@(private)
token :: proc(r: ^Text) -> (s: string, ok: bool) {
	for r.at < len(r.text) {
		c := r.text[r.at]
		switch c {
		case '"':
			end := strings.index_byte(r.text[r.at + 1:], '"')
			if end < 0 {
				return "", false
			}
			s = r.text[r.at + 1:][:end]
			r.at += end + 2
			return s, true
		case '{', '}', '[', ']':
			r.at += 1
			return r.text[r.at - 1:r.at], true
		case '/':
			for r.at < len(r.text) && r.text[r.at] != '\n' {
				r.at += 1
			}
		case:
			r.at += 1
		}
	}
	return "", false
}

// An element's block after its type: "name" "type" value pairs up to "}".
@(private)
read_element :: proc(r: ^Text, type: string) -> ^Element {
	e := new(Element)
	e.type = type
	append(&r.elements, e)
	token(r) // {
	attributes := make([dynamic]Attribute)
	for {
		name, ok := token(r)
		if !ok || name == "}" {
			break
		}
		kind, _ := token(r)
		a := Attribute {
			name = name,
		}
		switch {
		case kind == "element_array":
			token(r) // [
			list := make([dynamic]^Element)
			for {
				t, more := token(r)
				if !more || t == "]" {
					break
				}
				if t == "element" {
					id, _ := token(r)
					append(&list, reference(id))
				} else {
					append(&list, read_element(r, t))
				}
			}
			a.value = list[:]
		case strings.has_suffix(kind, "_array"):
			item := kind[:len(kind) - len("_array")]
			token(r) // [
			if text_kind(item) {
				list := make([dynamic]string)
				for {
					t, more := token(r)
					if !more || t == "]" {
						break
					}
					append(&list, t)
				}
				a.value = list[:]
			} else {
				numbers := make([dynamic]f32)
				for {
					t, more := token(r)
					if !more || t == "]" {
						break
					}
					append_numbers(&numbers, t)
				}
				a.value = typed_numbers(item, numbers[:])
			}
		case kind == "element":
			id, _ := token(r)
			a.value = reference(id)
		case text_kind(kind):
			v, _ := token(r)
			a.value = v
			switch name {
			case "id":
				e.id = v
			case "name":
				e.name = v
			}
		case number_kind(kind):
			v, _ := token(r)
			numbers := make([dynamic]f32, 0, 4)
			append_numbers(&numbers, v)
			a.value = typed_numbers(kind, numbers[:])
		case:
			// An inline element: its type, then its block.
			a.value = read_element(r, kind)
		}
		append(&attributes, a)
	}
	e.attributes = attributes[:]
	if e.id != "" {
		r.by_id[e.id] = e
	}
	return e
}

@(private)
reference :: proc(id: string) -> ^Element {
	return id == "" ? nil : new_clone(Element{type = REFERENCE, id = id})
}

@(private)
text_kind :: proc(kind: string) -> bool {
	switch kind {
	case "elementid", "string", "binary", "uint64":
		return true
	}
	return false
}

@(private)
number_kind :: proc(kind: string) -> bool {
	switch kind {
	case "int", "float", "bool", "vector2", "vector3", "vector4", "quaternion", "qangle", "angle", "matrix", "color", "time", "uint8":
		return true
	}
	return false
}

@(private)
append_numbers :: proc(out: ^[dynamic]f32, s: string) {
	rest := s
	for part in strings.fields_iterator(&rest) {
		v, ok := strconv.parse_f32(part)
		if !ok {
			// bool as text
			v = part == "true" ? 1 : 0
		}
		append(out, v)
	}
}

// Ints for the integer kinds, as binary files give them.
@(private)
typed_numbers :: proc(kind: string, numbers: []f32) -> Value {
	switch kind {
	case "int", "bool", "uint8", "color":
		ints := make([]i32, len(numbers))
		for v, i in numbers {
			ints[i] = i32(v)
		}
		return ints
	}
	return numbers
}

// ---- reading the tree -------------------------------------------------------------

@(private)
get :: proc(e: ^Element, name: string) -> Value {
	if e == nil {
		return nil
	}
	for a in e.attributes {
		if a.name == name {
			return a.value
		}
	}
	return nil
}

@(private)
element_of :: proc(v: Value) -> ^Element {
	e, _ := v.(^Element)
	return e
}

@(private)
elements_of :: proc(v: Value) -> []^Element {
	list, _ := v.([]^Element)
	return list
}

@(private)
floats_of :: proc(v: Value) -> []f32 {
	list, _ := v.([]f32)
	return list
}

@(private)
ints_of :: proc(v: Value) -> []i32 {
	list, _ := v.([]i32)
	return list
}

@(private)
text_of :: proc(e: ^Element, name: string) -> string {
	s, _ := get(e, name).(string)
	return s
}

// A number attribute, int or float.
@(private)
number_of :: proc(v: Value, fallback: f32) -> f32 {
	#partial switch n in v {
	case []f32:
		return n[0] if len(n) > 0 else fallback
	case []i32:
		return f32(n[0]) if len(n) > 0 else fallback
	case string:
		if x, ok := strconv.parse_f32(n); ok {
			return x
		}
	}
	return fallback
}

@(private)
bool_of :: proc(v: Value) -> bool {
	return number_of(v, 0) != 0
}

// A model file's DmeModel, or an animation file's skeleton.
@(private)
resolve_model :: proc(root: ^Element) -> ^Element {
	if m := element_of(get(root, "model")); m != nil {
		return m
	}
	return element_of(get(root, "skeleton"))
}

@(private)
clip_elements :: proc(root: ^Element) -> []^Element {
	list := element_of(get(root, "animationList"))
	return elements_of(get(list, "animations"))
}

@(private)
Clip_Timing :: struct {
	// The clip's own time at its first frame, and its time per second of playback.
	start:  f32,
	scale:  f32,
	frames: int,
	fps:    f32,
}

// Where an animation's frames lie in its channels' time: the exported range
// (exportTags' timeRange and frameCount), taken into the clip's time by its
// time frame; without export tags, from its first key to its last.
@(private)
clip_timing :: proc(root, clip: ^Element) -> (t: Clip_Timing) {
	tags := element_of(get(root, "exportTags"))
	t.fps = number_of(get(clip, "frameRate"), 0)
	if t.fps <= 0 {
		rate := strings.trim_suffix(text_of(tags, "frameRate"), "fps")
		t.fps, _ = strconv.parse_f32(rate)
	}
	if t.fps <= 0 {
		t.fps = 30
	}
	frame := element_of(get(clip, "timeFrame"))
	frame_start := number_of(get(frame, "start"), 0)
	offset := number_of(get(frame, "offset"), 0)
	t.scale = number_of(get(frame, "scale"), 1)
	if t.scale <= 0 {
		t.scale = 1
	}
	range := text_of(tags, "timeRange")
	if count := int(number_of(get(tags, "frameCount"), 0)); count > 0 && range != "" {
		dash := strings.index_byte(range[1:], '-') + 1
		first, _ := strconv.parse_f32(range[:dash > 0 ? dash : len(range)])
		t.start = (first - frame_start) * t.scale + offset
		t.frames = count
		return
	}
	low, high := max(f32), min(f32)
	for channel in elements_of(get(clip, "channels")) {
		log := element_of(get(channel, "log"))
		for layer in elements_of(get(log, "layers")) {
			times := floats_of(get(layer, "times"))
			if len(times) > 1 {
				low = min(low, times[0])
				high = max(high, times[len(times) - 1])
			}
		}
	}
	if low > high {
		t.frames = 1
		return
	}
	t.start = low
	t.frames = int((high - low) / t.scale * t.fps + 0.5) + 1
	return
}

@(private)
Building :: struct {
	skeleton:          model.Skeleton,
	bone_of:           map[^Element]int,
	bone_of_transform: map[^Element]int,
	shapes:            [dynamic]Shape,
}

@(private)
Shape :: struct {
	mesh:  ^Element,
	world: model.Transform,
	name:  string,
	// The bone it lies under, -1 for none.
	bone:  int,
}

// The forward parity a model DMX states; 0 when it states none or cannot be
// read. Files of one model that differ in it compile a quarter turn apart.
forward_parity :: proc(data: []byte) -> i32 {
	context.allocator = context.temp_allocator
	root, error := parse(data)
	if error != "" || root == nil {
		return 0
	}
	axis := element_of(get(root, "axisSystem"))
	if m := element_of(get(root, "skeleton")); axis == nil && m != nil {
		axis = element_of(get(m, "axisSystem"))
	}
	return axis != nil ? i32(number_of(get(axis, "forwardParity"), 0)) : 0
}

// The joint tree under a model; its nodes holding meshes become shapes.
@(private)
build_skeleton :: proc(root, m: ^Element) -> (b: Building) {
	b.bone_of = make(map[^Element]int, 128, context.temp_allocator)
	b.bone_of_transform = make(map[^Element]int, 128, context.temp_allocator)
	b.shapes = make([dynamic]Shape, context.temp_allocator)
	bones := make([dynamic]model.Bone)
	for c in elements_of(get(m, "children")) {
		visit(&b, &bones, c, -1, model.TRANSFORM_IDENTITY)
	}
	up := model.Up_Axis.Z
	axis := element_of(get(root, "axisSystem"))
	if axis == nil {
		axis = element_of(get(m, "axisSystem"))
	}
	if axis != nil {
		switch int(number_of(get(axis, "upAxis"), 3)) {
		case 1:
			up = .X
		case 2:
			up = .Y
		}
	}
	b.skeleton = {
		bones   = bones[:],
		up_axis = up,
	}
	return
}

@(private)
visit :: proc(b: ^Building, bones: ^[dynamic]model.Bone, e: ^Element, parent: int, parent_world: model.Transform) {
	if e == nil {
		return
	}
	local := model.TRANSFORM_IDENTITY
	transform := element_of(get(e, "transform"))
	if p := floats_of(get(transform, "position")); len(p) >= 3 {
		local.translation = {p[0], p[1], p[2]}
	}
	if q := floats_of(get(transform, "orientation")); len(q) >= 4 && (q[0] != 0 || q[1] != 0 || q[2] != 0 || q[3] != 0) {
		local.rotation = quaternion(x = q[0], y = q[1], z = q[2], w = q[3])
	}
	world := model.transform_mul(parent_world, local)
	if shape := element_of(get(e, "shape")); shape != nil && shape.type == "DmeMesh" {
		append(&b.shapes, Shape{mesh = shape, world = world, name = e.name, bone = parent})
		return
	}
	index := len(bones)
	append(bones, model.Bone{name = strings.clone(e.name), parent = parent, rest = local})
	b.bone_of[e] = index
	if transform != nil {
		b.bone_of_transform[transform] = index
	}
	for c in elements_of(get(e, "children")) {
		visit(b, bones, c, index, world)
	}
}

@(private)
read_mesh :: proc(shape: Shape, joint_bone: []int, materials: ^[dynamic]model.Material) -> (mesh: model.Mesh, ok: bool) {
	state := element_of(get(shape.mesh, "bindState"))
	if state == nil {
		state = element_of(get(shape.mesh, "currentState"))
	}
	positions := floats_of(get(state, "position$0"))
	position_index := ints_of(get(state, "position$0Indices"))
	if len(positions) < 3 || len(position_index) == 0 {
		return {}, false
	}
	normals := floats_of(get(state, "normal$0"))
	normal_index := ints_of(get(state, "normal$0Indices"))
	// v grows downwards unless flipVCoordinates says it grows up (Valve's
	// own files); the model's grows downwards.
	flip_v := bool_of(get(state, "flipVCoordinates"))
	// Older files say jointWeights/jointIndices, newer ones blendweights$0/blendindices$0.
	weights := floats_of(get(state, "jointWeights"))
	joint_list := ints_of(get(state, "jointIndices"))
	if len(weights) == 0 {
		weights = floats_of(get(state, "blendweights$0"))
		joint_list = ints_of(get(state, "blendindices$0"))
	}
	per_vertex := int(number_of(get(state, "jointCount"), 0))
	vertex_count := len(positions) / 3

	corners := len(position_index)
	mesh.name = strings.clone(shape.name)
	mesh.positions = make([][3]f32, corners)
	if len(normal_index) == corners {
		mesh.normals = make([][3]f32, corners)
	}
	extra := make([dynamic][][2]f32)
	for set := 0; ; set += 1 {
		field := set == 0 ? "texcoord$0" : fmt.tprintf("texcoord$%d", set)
		uvs := floats_of(get(state, field))
		if len(uvs) == 0 {
			break
		}
		indices := ints_of(get(state, strings.concatenate({field, "Indices"}, context.temp_allocator)))
		if len(indices) != corners {
			break
		}
		values := make([][2]f32, corners)
		for index, c in indices {
			if ui := int(index); ui >= 0 && ui < len(uvs) / 2 {
				values[c] = {uvs[ui * 2], flip_v ? 1 - uvs[ui * 2 + 1] : uvs[ui * 2 + 1]}
			}
		}
		if set == 0 {
			mesh.uvs = values
		} else {
			append(&extra, values)
		}
	}
	mesh.extra_uvs = extra[:]
	if colors := floats_of(get(state, "color$0")); len(colors) >= 4 {
		if indices := ints_of(get(state, "color$0Indices")); len(indices) == corners {
			mesh.colors = make([][4]f32, corners)
			for index, c in indices {
				if ci := int(index); ci >= 0 && ci < len(colors) / 4 {
					copy(mesh.colors[c][:], colors[ci * 4:][:4])
				}
			}
		}
	}
	skinned := per_vertex > 0 && len(weights) >= vertex_count * per_vertex && len(joint_list) >= vertex_count * per_vertex
	if skinned {
		mesh.joints = make([][4]u16, corners)
		mesh.weights = make([][4]f32, corners)
	}
	for c in 0 ..< corners {
		pi := int(position_index[c])
		if pi < 0 || pi >= vertex_count {
			continue
		}
		p := positions[pi * 3:][:3]
		mesh.positions[c] = model.transform_point(shape.world, {p[0], p[1], p[2]})
		if mesh.normals != nil {
			if ni := int(normal_index[c]); ni >= 0 && ni < len(normals) / 3 {
				n := normals[ni * 3:][:3]
				mesh.normals[c] = model.rotate(shape.world.rotation, {n[0], n[1], n[2]})
			}
		}
		if skinned {
			strongest: model.Source_Influence
			for k in 0 ..< per_vertex {
				w := weights[pi * per_vertex + k]
				j := int(joint_list[pi * per_vertex + k])
				if w > 0 && j >= 0 && j < len(joint_bone) && joint_bone[j] >= 0 {
					if per_vertex > 4 {
						// Any four of them may be the ones that count.
						model.add_influence(&strongest, u16(joint_bone[j]), w)
						continue
					}
					mesh.joints[c][k] = u16(joint_bone[j])
					mesh.weights[c][k] = w
				}
			}
			if per_vertex > 4 {
				mesh.joints[c], mesh.weights[c] = strongest.joints, strongest.weights
			}
		}
	}
	// Faces: corner indices, each polygon ended by -1, fanned into triangles.
	indices := make([dynamic]u32)
	parts := make([dynamic]model.Mesh_Part)
	polygon := make([dynamic]u32, context.temp_allocator)
	for set in elements_of(get(shape.mesh, "faceSets")) {
		material := -1
		if m := element_of(get(set, "material")); m != nil {
			name := base_name(text_of(m, "mtlName"))
			for existing, i in materials {
				if existing.name == name {
					material = i
				}
			}
			if material < 0 {
				material = len(materials)
				append(materials, model.Material{name = strings.clone(name), base_color = {1, 1, 1, 1}, texture = -1})
			}
		}
		first := len(indices)
		clear(&polygon)
		for k in ints_of(get(set, "faces")) {
			if k < 0 {
				for t in 1 ..< len(polygon) - 1 {
					append(&indices, polygon[0], polygon[t], polygon[t + 1])
				}
				clear(&polygon)
			} else if int(k) < corners {
				append(&polygon, u32(k))
			}
		}
		append(&parts, model.Mesh_Part{first = first, count = len(indices) - first, material = material})
	}
	mesh.indices = indices[:]
	mesh.parts = parts[:]
	// Positions and normals have independent indices at a split edge.
	expand :: proc(values: []f32, sparse, corner: []i32, scratch: [][3]f32, transform: model.Transform) -> [][3]f32 {
		mem.zero_slice(scratch)
		for k in 0 ..< min(len(sparse), len(values) / 3) {
			if p := int(sparse[k]); p >= 0 && p < len(scratch) {
				d := [3]f32{values[k * 3], values[k * 3 + 1], values[k * 3 + 2]}
				scratch[p] = model.rotate(transform.rotation, transform.scale * d)
			}
		}
		out := make([][3]f32, len(corner))
		for p, c in corner {
			if p >= 0 && int(p) < len(scratch) {
				out[c] = scratch[p]
			}
		}
		return out
	}
	morphs := make([dynamic]model.Morph)
	states := elements_of(get(shape.mesh, "deltaStates"))
	if len(states) > 0 {
		scratch := make([][3]f32, max(vertex_count, len(normals) / 3), context.temp_allocator)
		orientation := shape.world
		orientation.scale = 1
		for delta in states {
			morph := model.Morph{name = strings.clone(delta.name)}
			morph.deltas = expand(floats_of(get(delta, "position$0")), ints_of(get(delta, "position$0Indices")), position_index, scratch[:vertex_count], shape.world)
			if ni := ints_of(get(delta, "normal$0Indices")); len(ni) > 0 && len(normal_index) == corners {
				morph.normal_deltas = expand(floats_of(get(delta, "normal$0")), ni, normal_index, scratch[:len(normals) / 3], orientation)
			}
			append(&morphs, morph)
		}
	}
	mesh.morphs = morphs[:]
	return mesh, len(indices) > 0
}

// The last part of a material path: s&box names materials by file.
@(private)
base_name :: proc(path: string) -> string {
	name := path
	if i := strings.last_index_any(name, `/\`); i >= 0 {
		name = name[i + 1:]
	}
	return strings.trim_suffix(name, ".vmat")
}

@(private = "file")
any_set :: proc(values: []f32) -> bool {
	for v in values {
		if v != 0 {
			return true
		}
	}
	return false
}

// What of a model's file read does not take, so that writing the model again
// would lose it; "" for nothing.
kept_out :: proc(data: []byte) -> string {
	context.allocator = context.temp_allocator
	root, error := parse(data)
	if error != "" || root == nil {
		return ""
	}
	combination := element_of(get(root, "combinationOperator"))
	for control in elements_of(get(combination, "controls")) {
		names, _ := get(control, "rawControlNames").([]string)
		if bool_of(get(control, "stereo")) || len(names) > 1 {
			return "face controls that move several shapes at once"
		}
		if bool_of(get(control, "eyelid")) || any_set(floats_of(get(control, "wrinkleScales"))) {
			return "face controls for eyelids or wrinkles"
		}
	}
	if len(elements_of(get(combination, "dominators"))) > 0 {
		return "face controls that hold others back"
	}
	m := resolve_model(root)
	if m == nil {
		return ""
	}
	b := build_skeleton(root, m)
	for e in b.bone_of {
		if element_of(get(e, "shape")) != nil {
			return "attachments"
		}
	}
	for shape in b.shapes {
		state := element_of(get(shape.mesh, "bindState"))
		if state == nil {
			state = element_of(get(shape.mesh, "currentState"))
		}
		format, _ := get(state, "vertexFormat").([]string)
		for field in format {
			at := strings.index_byte(field, '$')
			switch at < 0 ? field : field[:at] {
			case "position", "normal", "tangent", "texcoord", "blendweights", "blendindices", "jointWeights", "jointIndices", "balance":
				continue
			}
			// All nothing is what it has without it.
			values := floats_of(get(state, field))
			if field == "color$0" || len(values) > 0 && !any_set(values) {
				continue
			}
			return fmt.tprintf("painted vertex data (%s)", field)
		}
		if get(state, "color$0") != nil && len(floats_of(get(state, "color$0"))) == 0 {
			return "vertex colours Toolgun does not read"
		}
		if shape.bone >= 0 && number_of(get(state, "jointCount"), 0) == 0 {
			return "a part without skin that is fixed to a bone"
		}
	}
	return ""
}
