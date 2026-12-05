// s&box Shader Graph files: a graph (.shdrgrph) or a subgraph function
// (.shdrfunc), JSON holding the nodes with their class (_class), id and
// properties. Saving a graph in s&box writes its compiled code beside it as a
// .shader of the same name.
package shadergraph

import "core:fmt"

import "../../jsondoc"

Node :: struct {
	class:      string,
	identifier: string,
	// A subgraph node's function file (SubgraphPath).
	subgraph:   string,
	properties: jsondoc.Object,
}

Graph :: struct {
	description: string,
	blend_mode:  string,
	nodes:       [dynamic]Node,
}

read :: proc(text: string, allocator := context.allocator) -> (graph: Graph, error: string) {
	context.allocator = allocator
	value, parse_error, ok := jsondoc.parse(text)
	if !ok {
		return graph, fmt.aprintf("not valid JSON: %s", parse_error)
	}
	root, is_object := value.(jsondoc.Object)
	if !is_object {
		return graph, "not a Shader Graph: no object at the top"
	}
	str :: proc(o: jsondoc.Object, key: string) -> string {
		v, _ := jsondoc.get(o, key)
		s, _ := v.(string)
		return s
	}
	graph.description = str(root, "Description")
	graph.blend_mode = str(root, "BlendMode")
	nodes, has_nodes := jsondoc.get(root, "nodes")
	list, is_list := nodes.(jsondoc.Array)
	if !has_nodes || !is_list {
		return graph, "not a Shader Graph: no nodes"
	}
	for item in list {
		o, is_node := item.(jsondoc.Object)
		if !is_node {
			continue
		}
		n := Node{class = str(o, "_class"), identifier = str(o, "Identifier"), properties = o}
		n.subgraph = str(o, "SubgraphPath")
		append(&graph.nodes, n)
	}
	return graph, ""
}
