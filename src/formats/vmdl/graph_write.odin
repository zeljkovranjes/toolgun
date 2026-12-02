package vmdl

import "core:fmt"
import "core:hash"
import "core:strings"

// A starter AnimGraph2 graph (.ag), written the way s&box's editor writes
// them (the stock human.ag and the sandbox weapons' graphs): clips blended
// by one float parameter (the ground speed), and the AnimGraph2 skeleton
// (.skel) such a graph needs when the model has none.

// A clip the starter graph blends in at a value of its parameter.
Graph_Clip :: struct {
	// The .anim as s&box references it: its GUID (from its .meta) and path.
	id, path: string,
	value:    f32,
	label:    string,
}

Starter_Graph_Doc :: struct {
	model_id, model_path:       string,
	skeleton_id, skeleton_path: string,
	// The float parameter blended by ("move_groundspeed", which s&box's
	// CitizenAnimationHelper sets) and its range.
	parameter:                  string,
	parameter_max:              f32,
	// By value, lowest first.
	clips:                      []Graph_Clip,
}

// The graph's JSON. Node identifiers are made from the model's path and each
// node's part, so writing the same graph twice gives the same file.
write_starter_graph :: proc(g: Starter_Graph_Doc, allocator := context.allocator) -> string {
	b := strings.builder_make(0, 4096 + 1200 * len(g.clips), allocator)
	id :: proc(g: Starter_Graph_Doc, part: string) -> string {
		return node_id(g.model_path, part)
	}
	result, blend, parameter_node, parameter := id(g, "result"), id(g, "blend"), id(g, "parameter node"), id(g, "parameter")
	w :: proc(b: ^strings.Builder, args: ..any) {
		for a in args {
			fmt.sbprint(b, a)
		}
	}
	w(&b, "{\n  \"Version\": 1,\n  \"nodes\": [\n")
	w(&b, "    {\n      \"_class\": \"PoseResultNode\",\n      \"Pose\": {\n        \"Identifier\": ", quoted(blend), ",\n        \"Output\": \"Result\"\n      },\n")
	w(&b, "      \"Identifier\": ", quoted(result), ",\n      \"Position\": \"640,0\",\n      \"HandleOffsets\": {}\n    },\n")
	w(&b, "    {\n      \"_class\": \"FloatParameterNode\",\n      \"ParameterIdentifier\": ", quoted(parameter), ",\n      \"ParameterName\": ", quoted(g.parameter), ",\n")
	w(&b, "      \"Identifier\": ", quoted(parameter_node), ",\n      \"Position\": \"0,0\",\n      \"HandleOffsets\": {}\n    },\n")
	w(&b, "    {\n      \"_class\": \"Blend1DNode\",\n      \"Parameter\": {\n        \"Identifier\": ", quoted(parameter_node), ",\n        \"Output\": \"Value\"\n      },\n      \"Points\": [\n")
	for c, i in g.clips {
		clip_node := id(g, fmt.tprintf("clip %d", i))
		w(&b, "        {\n          \"Name\": ", quoted(c.label), ",\n          \"Value\": ", number_text(c.value), ",\n          \"Graph\": {\n            \"Version\": 1,\n            \"nodes\": [\n")
		w(&b, "              {\n                \"_class\": \"PoseResultNode\",\n                \"Pose\": {\n                  \"Identifier\": ", quoted(clip_node), ",\n                  \"Output\": \"Result\"\n                },\n")
		w(&b, "                \"Identifier\": ", quoted(id(g, fmt.tprintf("clip result %d", i))), ",\n                \"Position\": \"320,0\",\n                \"HandleOffsets\": {}\n              },\n")
		w(&b, "              {\n                \"_class\": \"AnimationClipNode\",\n                \"Loop\": true,\n                \"SampleRootMotion\": true,\n                \"GraphEvents\": [],\n")
		w(&b, "                \"PlayInReverse\": {\n                  \"Identifier\": null,\n                  \"Output\": null\n                },\n")
		w(&b, "                \"ResetTime\": {\n                  \"Identifier\": null,\n                  \"Output\": null\n                },\n")
		w(&b, "                \"DefaultVariationData\": {\n                  \"AnimationName\": {\n                    \"Id\": ", quoted(c.id), ",\n                    \"Path\": ", quoted(c.path), "\n                  },\n")
		w(&b, "                  \"SpeedMultiplier\": 1,\n                  \"StartSyncEventOffset\": 0\n                },\n                \"Overrides\": [],\n")
		w(&b, "                \"Identifier\": ", quoted(clip_node), ",\n                \"Position\": \"0,0\",\n                \"HandleOffsets\": {}\n              }\n")
		w(&b, "            ]\n          }\n        }", i + 1 < len(g.clips) ? ",\n" : "\n")
	}
	w(&b, "      ],\n      \"Loop\": true,\n      \"Identifier\": ", quoted(blend), ",\n      \"Position\": \"320,0\",\n      \"HandleOffsets\": {}\n    }\n  ],\n")
	w(&b, "  \"Model\": {\n    \"Id\": ", quoted(g.model_id), ",\n    \"Path\": ", quoted(g.model_path), "\n  },\n")
	w(&b, "  \"Skeleton\": {\n    \"Id\": ", quoted(g.skeleton_id), ",\n    \"Path\": ", quoted(g.skeleton_path), "\n  },\n")
	w(&b, "  \"parameters\": [\n    {\n      \"Identifier\": ", quoted(parameter), ",\n      \"Type\": \"Float\",\n      \"Name\": ", quoted(g.parameter), ",\n      \"Group\": \"Movement\",\n")
	w(&b, "      \"RuntimeDefaultFloat\": 0,\n      \"RuntimeDefaultBool\": false,\n      \"RuntimeDefaultID\": \"\",\n      \"RuntimeDefaultVector\": \"0,0,0\",\n")
	w(&b, "      \"DefaultFloat\": 0,\n      \"Min\": 0,\n      \"Max\": ", number_text(g.parameter_max), ",\n      \"DefaultBool\": false,\n      \"DefaultID\": \"\",\n")
	w(&b, "      \"EnumTypeName\": \"\",\n      \"ExpectedValues\": [],\n      \"ResolvedOptions\": [],\n      \"DefaultVector\": \"0,0,0\",\n")
	w(&b, "      \"PreviewStartTargetIsSet\": false,\n      \"PreviewStartTargetIsBone\": false,\n      \"PreviewStartBone\": \"\"\n    }\n  ],\n")
	w(&b, "  \"virtualParameters\": []\n}\n")
	return strings.to_string(b)
}

// An AnimGraph2 skeleton taking its bones from a model's mesh file, at the
// model's scale onto inches.
write_skeleton_document :: proc(source: string, scale: f32, allocator := context.allocator) -> string {
	return fmt.aprintf("%s\n{{\n\t_class = \"CSkeletonDocument\"\n\tm_sourceFilename = \"%s\"\n\tm_additionalSourceFilenames = [  ]\n\tm_flGlobalScale = %s\n\tm_boneMaskSetDefinitions = [  ]\n}}\n", GENERIC_HEADER, source, number_text(scale > 0 ? scale : 1), allocator = allocator)
}

// A GUID-shaped identifier made from two strings (FNV-1a over both, twice).
node_id :: proc(seed, part: string, allocator := context.temp_allocator) -> string {
	bytes: [16]byte
	a := hash.fnv64a(transmute([]byte)seed) ~ hash.fnv64a(transmute([]byte)part)
	b := hash.fnv64a(transmute([]byte)part, a)
	for i in 0 ..< 8 {
		bytes[i] = byte(a >> (8 * u64(i)))
		bytes[8 + i] = byte(b >> (8 * u64(i)))
	}
	return guid_text(bytes, allocator)
}

@(private = "file")
quoted :: proc(s: string) -> string {
	if s == "" {
		return "\"\""
	}
	b := strings.builder_make(0, len(s) + 2, context.temp_allocator)
	strings.write_byte(&b, '"')
	for c in s {
		switch c {
		case '"', '\\':
			strings.write_byte(&b, '\\')
			strings.write_rune(&b, c)
		case:
			strings.write_rune(&b, c)
		}
	}
	strings.write_byte(&b, '"')
	return strings.to_string(b)
}

@(private = "file")
number_text :: proc(v: f32) -> string {
	buffer := make([]byte, 32, context.temp_allocator)
	return format_number(buffer, v)
}
