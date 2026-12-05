package unreal

import "core:encoding/json"
import "core:strings"

// A material's (or material function's) node graph as the helper writes it
// for an editor package: the material's inputs (BaseColor, Normal, ...),
// each wired to a node's output, and every expression node by name with its
// properties as Unreal saved them.

// A wire into an input: the node, which of its outputs, and the channels
// taken from it (all of them when masked is false).
Graph_Input :: struct {
	node:    string,
	output:  int,
	masked:  bool,
	mask:    [4]bool,
}

Graph_Node :: struct {
	// The expression class without "MaterialExpression" (Multiply, TextureSample).
	class:      string,
	properties: json.Object,
}

Graph :: struct {
	inputs: map[string]Graph_Input,
	nodes:  map[string]Graph_Node,
}

// What a .mat.json holds: the material (its parameters, parent and blend
// settings) and, for an editor package, its graph.
Material_Export :: struct {
	material:  Material,
	// Material, MaterialInstanceConstant, MaterialFunction, ...
	type:      string,
	graph:     Graph,
	has_graph: bool,
}

read_material_export :: proc(data: []byte, allocator := context.allocator) -> (e: Material_Export, error: string) {
	context.allocator = allocator
	value, err := json.parse(data, json.DEFAULT_SPECIFICATION, true)
	if err != nil {
		return {}, "the material's JSON does not parse"
	}
	o := object(value)
	e.type = text(o["Type"])
	if !strings.has_prefix(e.type, "MaterialFunction") {
		list, read_error := read_json(data)
		if read_error != "" {
			return {}, read_error
		}
		if len(list) > 0 {
			e.material = list[0]
		}
	} else {
		e.material.name = text(o["Name"])
		e.material.class = e.type
	}
	g, has := o["Graph"]
	if !has {
		return e, ""
	}
	go := object(g)
	e.has_graph = true
	e.graph.inputs = make(map[string]Graph_Input)
	for key, v in object(go["inputs"]) {
		if input, ok := read_input(v); ok {
			e.graph.inputs[key] = input
		}
	}
	e.graph.nodes = make(map[string]Graph_Node)
	for key, v in object(go["nodes"]) {
		n := object(v)
		e.graph.nodes[key] = {class = text(n["class"]), properties = object(n["properties"])}
	}
	expand_attributes(&e.graph)
	return e, ""
}

// A material made with Use Material Attributes wires one MaterialAttributes
// input to a SetMaterialAttributes (its Inputs list, by display name) or a
// MakeMaterialAttributes (an input per attribute): taken as the attributes'
// own inputs. An input wired directly stays.
@(private)
expand_attributes :: proc(g: ^Graph) {
	root, has := g.inputs["MaterialAttributes"]
	if !has {
		return
	}
	node, found := g.nodes[root.node]
	if !found {
		return
	}
	attributes := [?]string{"BaseColor", "Metallic", "Specular", "Roughness", "Normal", "EmissiveColor", "Opacity", "OpacityMask", "AmbientOcclusion"}
	switch node.class {
	case "SetMaterialAttributes":
		for v in array(node.properties["Inputs"]) {
			input, ok := read_input(v)
			if !ok {
				continue
			}
			key, _ := strings.remove_all(text(object(v)["InputName"]), " ", context.temp_allocator)
			for a in attributes {
				if key == a && a not_in g.inputs {
					g.inputs[a] = input
				}
			}
		}
	case "MakeMaterialAttributes":
		for a in attributes {
			if input, ok := node_input(node, a); ok && a not_in g.inputs {
				g.inputs[a] = input
			}
		}
	}
}

// An FExpressionInput ({Expression, OutputIndex, Mask, MaskR...}); false
// when nothing is wired.
read_input :: proc(v: json.Value) -> (input: Graph_Input, ok: bool) {
	o := object(v)
	if o == nil {
		return {}, false
	}
	name := text(o["ExpressionName"])
	if name == "" || name == "None" {
		if e := object(o["Expression"]); e != nil {
			name = object_name_tail(text(e["ObjectPath"]))
		}
	}
	if name == "" || name == "None" {
		return {}, false
	}
	input.node = name
	input.output = integer(o["OutputIndex"])
	input.masked = integer(o["Mask"]) != 0
	input.mask = {integer(o["MaskR"]) != 0, integer(o["MaskG"]) != 0, integer(o["MaskB"]) != 0, integer(o["MaskA"]) != 0}
	return input, true
}

// /Game/M.M_Chair.MaterialExpressionMultiply_2 to MaterialExpressionMultiply_2.
@(private)
object_name_tail :: proc(path: string) -> string {
	if dot := strings.last_index_byte(path, '.'); dot >= 0 {
		return path[dot + 1:]
	}
	return path
}

// A node's property as a number (0 when absent or not one).
node_number :: proc(n: Graph_Node, key: string, fallback: f32 = 0) -> f32 {
	return number(n.properties[key], fallback)
}

node_has :: proc(n: Graph_Node, key: string) -> bool {
	_, ok := n.properties[key]
	return ok
}

node_text :: proc(n: Graph_Node, key: string) -> string {
	return text(n.properties[key])
}

node_bool :: proc(n: Graph_Node, key: string) -> bool {
	return flag(n.properties[key])
}

// A colour property ({R, G, B, A}).
node_color :: proc(n: Graph_Node, key: string, fallback: [4]f32) -> [4]f32 {
	o := object(n.properties[key])
	if o == nil {
		return fallback
	}
	return {number(o["R"], 0), number(o["G"], 0), number(o["B"], 0), number(o["A"], 1)}
}

// An object property's package path (Texture, MaterialFunction).
node_object :: proc(n: Graph_Node, key: string) -> string {
	o := object(n.properties[key])
	if o == nil {
		return ""
	}
	return object_path(text(o["ObjectPath"]))
}

// An object property's object name (a NamedRerouteUsage's Declaration: the
// node it reads).
node_reference_name :: proc(n: Graph_Node, key: string) -> string {
	o := object(n.properties[key])
	if o == nil {
		return ""
	}
	return object_name_tail(text(o["ObjectPath"]))
}

node_input :: proc(n: Graph_Node, key: string) -> (Graph_Input, bool) {
	return read_input(n.properties[key])
}

// A function call's inputs in order: each one's wire, when wired.
node_function_inputs :: proc(n: Graph_Node, allocator := context.allocator) -> (wires: []Graph_Input, wired: []bool) {
	list := array(n.properties["FunctionInputs"])
	wires = make([]Graph_Input, len(list), allocator)
	wired = make([]bool, len(list), allocator)
	for v, i in list {
		wires[i], wired[i] = read_input(object(v)["Input"])
	}
	return
}

// A text field of each entry in a list (a function call's FunctionInputs'
// ExpressionInputId, its FunctionOutputs' ExpressionOutputId): "" when absent.
node_list_texts :: proc(n: Graph_Node, key: string, field: string, allocator := context.allocator) -> []string {
	list := array(n.properties[key])
	out := make([]string, len(list), allocator)
	for v, i in list {
		out[i] = text(object(v)[field])
	}
	return out
}

// Inputs kept in a list (Custom's Inputs, Switch's, ...): each one's wire.
node_list_inputs :: proc(n: Graph_Node, key: string, field: string, allocator := context.allocator) -> (wires: []Graph_Input, wired: []bool) {
	list := array(n.properties[key])
	wires = make([]Graph_Input, len(list), allocator)
	wired = make([]bool, len(list), allocator)
	for v, i in list {
		wires[i], wired[i] = read_input(object(v)[field])
	}
	return
}
