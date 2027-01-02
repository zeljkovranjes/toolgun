package tests

import "core:mem/virtual"
import "core:strings"
import "core:testing"

import "../src/jsondoc"

@(test)
round_trip_keeps_order_and_text :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	// A project file as the engine writes one.
	text := `{
  "Title": "Skateboard \"Pro\"",
  "Resources": "skater/*.sman\nskater/*.json",
  "PackageReferences": [],
  "EditorReferences": null,
  "Metadata": {
    "Ratio": -1.5e3,
    "Tags": [
      "gameplay",
      "skateboard — grind"
    ]
  }
}`
	value, error, ok := jsondoc.parse(text)
	testing.expect(t, ok, error)
	testing.expect_value(t, jsondoc.to_string(value), text)
}

@(test)
what_the_engine_refuses_is_refused :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	cases := [][2]string {
		{"{\n  \"A\": 1,\n}", "line 3, column 1: trailing comma before '}'"},
		{"{'A': 1}", "strings must be in double quotes"},
		{"{\"A\": 0x10}", "0x10 is not a JSON number"},
		{"{\"A\": ", "expected a value, found end of file"},
	}
	for c in cases {
		_, error, ok := jsondoc.parse(c[0])
		testing.expectf(t, !ok && strings.contains(error, c[1]), "%q: %q does not say %q", c[0], error, c[1])
	}
}

// A document is changed at one place and every other byte stays, its comments
// most of all; a value put in and taken out again leaves the text as it was.
@(test)
text_is_changed_where_it_is_asked :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	OWN :: `// mine
{
	"feet": ["paw_L", "paw_R"], // the paws, measured by hand
	/* as the vet
	   says */
	"weight_kg": 30.50, // with fur
	"clips": {
		"Walk": {"loops": true, "ignore": ["slide"]}
		// more to come
	}
}
`
	Case :: struct {
		out, want: string,
	}
	set :: proc(text: string, keys: []string, value: jsondoc.Value) -> string {
		out, ok := jsondoc.text_set(text, keys, value)
		return ok ? out : "refused"
	}
	more, _ := jsondoc.text_append(OWN, {"clips", "walk", "ignore"}, string("jolt"))
	kicked := set(OWN, {"clips", "Kick"}, jsondoc.Object{})
	list: jsondoc.Array
	append(&list, string("a"))
	swapped := proc(from, to: string) -> string {
		out, _ := strings.replace_all(OWN, from, to)
		return out
	}
	for c, i in ([]Case {
		{set(OWN, {"weight_kg"}, jsondoc.Number("12")), swapped("30.50", "12")},
		{more, swapped(`["slide"]`, `["slide", "jolt"]`)},
		{jsondoc.text_remove_item(more, {"clips", "Walk", "ignore"}, 1), OWN},
		{kicked, swapped("\"slide\"]}\n\t\t// more to come", "\"slide\"]},\n\t\t// more to come\n\t\t\"Kick\": {}")},
		{jsondoc.text_remove(OWN, {"Weight_kg"}), swapped(`"weight_kg": 30.50,`, "")},
		{jsondoc.text_remove_item(OWN, {"clips", "Walk", "ignore"}, 0), swapped(`, "ignore": ["slide"]`, "")},
		{set(OWN, {"feet", "L"}, true), "refused"},
		{set("{}", {"a", "b"}, jsondoc.Number("1")), "{\n  \"a\": {\n    \"b\": 1\n  }\n}"},
		{set(`{"a": 1}`, {"b"}, list), "{\"a\": 1,\n  \"b\": [\n    \"a\"\n  ]\n}"},
		{set("{\r\n  \"a\": \"}, // no\"\r\n}\r\n", {"b"}, false), "{\r\n  \"a\": \"}, // no\",\r\n  \"b\": false\r\n}\r\n"},
		{jsondoc.text_remove(`{"a": {"b": 1}, "c": 2}`, {"a", "b"}), `{"c": 2}`},
		{jsondoc.text_remove("{\n  \"a\": 1,\n  \"c\": 2\n}", {"a"}), "{\n  \"c\": 2\n}"},
	}) {
		testing.expectf(t, c.out == c.want, "%d:\n%s\nis not\n%s", i, c.out, c.want)
		if c.want != "refused" {
			_, error, ok := jsondoc.parse(c.out)
			testing.expectf(t, ok, "%d: %s", i, error)
		}
	}
}
