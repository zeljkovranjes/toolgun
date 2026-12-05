package shaderq

import "core:fmt"
import "core:slice"

import "../../formats/shadergraph"

// What a Shader Graph node costs, by its class: texture reads, and what else
// makes it dear. Nodes not listed are arithmetic.
GRAPH_COSTS := [?]struct {
	class: string,
	taps:  int,
	what:  string,
}{{"TextureSampler", 1, "texture read"}, {"TextureCube", 1, "cube map read"}, {"TextureTriplanar", 3, "triplanar: three texture reads"}, {"NormapMapTriplanar", 3, "triplanar normal map: three texture reads"}, {"SceneColor", 1, "frame buffer read"}, {"Depth", 1, "depth read"}, {"VoronoiNoise", 0, "Voronoi noise: 9 cells per pixel"}, {"SimplexNoise", 0, "simplex noise"}, {"ValueNoise", 0, "value noise"}, {"FuzzyNoise", 0, "hash noise (cheap)"}, {"SubgraphNode", 0, "subgraph"}}

Graph_Count :: struct {
	class: string,
	what:  string,
	count: int,
	taps:  int,
}

// The graph's costly nodes by class, a subgraph's nodes counted where it is
// used (subgraphs maps a SubgraphPath to its read graph).
graph_costs :: proc(graph: shadergraph.Graph, subgraphs: map[string]shadergraph.Graph, allocator := context.allocator) -> (counts: [dynamic]Graph_Count, taps: int) {
	context.allocator = allocator
	add :: proc(counts: ^[dynamic]Graph_Count, graph: shadergraph.Graph, subgraphs: map[string]shadergraph.Graph, taps: ^int, depth: int) {
		if depth > 8 {
			return
		}
		for n in graph.nodes {
			if n.class == "SubgraphNode" {
				if sub, ok := subgraphs[n.subgraph]; ok {
					add(counts, sub, subgraphs, taps, depth + 1)
				}
			}
			for c in GRAPH_COSTS {
				if c.class != n.class {
					continue
				}
				found := false
				for &have in counts {
					if have.class == n.class {
						have.count += 1
						have.taps += c.taps
						found = true
					}
				}
				if !found {
					append(counts, Graph_Count{c.class, c.what, 1, c.taps})
				}
				taps^ += c.taps
			}
		}
	}
	add(&counts, graph, subgraphs, &taps, 0)
	slice.sort_by(counts[:], proc(a, b: Graph_Count) -> bool {return a.taps > b.taps || (a.taps == b.taps && a.count > b.count)})
	return
}

graph_count_text :: proc(c: Graph_Count, allocator := context.temp_allocator) -> string {
	if c.taps > 0 {
		return fmt.aprintf("%d × %s (%s), %d reads", c.count, c.class, c.what, c.taps, allocator = allocator)
	}
	return fmt.aprintf("%d × %s (%s)", c.count, c.class, c.what, allocator = allocator)
}
