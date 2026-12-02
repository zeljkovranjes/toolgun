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
