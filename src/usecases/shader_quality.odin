// Shader quality: reads a shader (Slang, legacy VFX, or a Shader
// Graph and the .shader it compiles to) with its includes, finds what makes
// it expensive, and writes it again with quality tiers the video settings
// pick (the sbox.game tutorial "Writing shaders that respond to Quality
// Settings"): the tiered shader, the readable sidecar of each tier's values,
// the C# that sets the tier, and a bench that measures each tier in s&box.
package usecases

import "core:fmt"
import "core:path/filepath"
import "core:strings"
import "core:time"

import ac "../domain/assetcheck"
import sq "../domain/shaderq"
import "../domain"
import "../formats/hlsl"
import "../formats/shadergraph"
import "../formats/texture"

// One part's values set from outside (--set ID=1,2,3,4).
Shader_Quality_Set :: struct {
	id:     string,
	values: [sq.Tier]int,
}

Shader_Quality_Request :: struct {
	path:      string,
	// The install, for the engine's includes; empty reads none.
	engine:    string,
	// The project the C# goes into; empty finds the .sbproj above the shader.
	project:   string,
	name:      string,
	mode:      Maybe(sq.Mode),
	follow:    Maybe(sq.Follow),
	output:    string,
	sets:      []Shader_Quality_Set,
	// Writes the tiered shader, the sidecar and the C#.
	write:     bool,
	// Writes the bench too (editor C#: toolgun/Measure … levels).
	bench:     bool,
	// Moves the values one step from the bench's results.
	tune:      bool,
	// Points the project's .vmat files that use the shader at the tiered one.
	materials: bool,
}

Shader_Quality :: struct {
	// The file asked about, and the .shader read for it (a graph's own).
	path, shader:  string,
	is_graph:      bool,
	graph_counts:  [dynamic]sq.Graph_Count,
	graph_taps:    int,
	program:       sq.Program,
	analysis:      sq.Analysis,
	plan:          sq.Plan,
	costs:         [sq.Tier]sq.Cost,
	sidecar:       string,
	had_sidecar:   bool,
	output:        string,
	project:       string,
	written:       [dynamic]string,
	// The bench's folder, and its results when it has run.
	bench_folder:  string,
	bench:         sq.Bench,
	has_bench:     bool,
	tuned:         [dynamic]string,
	settled:       bool,
	// Materials using the shader as written.
	materials:     [dynamic]string,
	notes:         [dynamic]string,
	seconds:       f64,
}

// Whether a file is a shader or a shader graph, by its name.
shader_quality_reads :: proc(path: string) -> bool {
	switch strings.to_lower(filepath.ext(path), context.temp_allocator) {
	case ".shdrgrph", ".shdrfunc", ".shader", ".hlsl", ".fxc", ".slang", ".slangh":
		return true
	}
	return false
}

shader_quality :: proc(s: Services, request: Shader_Quality_Request, allocator := context.allocator) -> (q: Shader_Quality, error: string) {
	context.allocator = allocator
	start := time.now()
	defer q.seconds = time.duration_seconds(time.since(start))
	path := s.files.absolute_path(request.path, context.allocator)
	q.path = path
	if s.files.kind(path) != .File {
		return q, fmt.aprintf("%s is not a file", path)
	}
	q.shader = path
	switch strings.to_lower(filepath.ext(path), context.temp_allocator) {
	case ".shdrgrph", ".shdrfunc":
		q.is_graph = true
		if e := read_graph(s, &q, path); e != "" {
			return q, e
		}
		q.shader = strings.concatenate({path[:len(path) - len(filepath.ext(path))], ".shader"})
		if s.files.kind(q.shader) != .File {
			append(&q.notes, fmt.aprintf("%s is not there yet: open the graph in s&box's Shader Graph and save it once (it writes its code beside itself), then run toolgun again to tier it.", filepath.base(q.shader)))
			// The names and settings it will get, as a Slang surface's: an attribute, never a combo.
			surface := sq.Analysis{kind = .Material}
			q.plan = sq.make_plan(&surface, q.shader, nil)
			q.plan.mode = .Attribute
			return q, ""
		}
	case ".shader", ".hlsl", ".fxc", ".slang", ".slangh":
	case:
		return q, fmt.aprintf("%s is not a shader: choose a Slang or VFX .shader, .slang, .slangh, .hlsl or Shader Graph file", filepath.base(path))
	}
	q.project = request.project
	if q.project == "" {
		q.project = project_above(s, q.shader)
	}
	if e := read_program(s, &q, request.engine); e != "" {
		return q, e
	}
	q.analysis = sq.analyse(&q.program)

	// The sidecar: the values as last written, edits kept.
	q.sidecar = sq.sidecar_name(q.shader)
	old: Maybe(sq.Plan)
	if data, ok := s.files.read_file(q.sidecar, context.allocator); ok {
		previous, e := sq.read_sidecar(string(data))
		if e != "" {
			return q, fmt.aprintf("%s: %s", q.sidecar, e)
		}
		old = previous
		q.had_sidecar = true
	}
	q.plan = sq.make_plan(&q.analysis, q.shader, old)
	if request.name != "" {
		q.plan.name = strings.to_upper(request.name)
	}
	// Both --name and the editable sidecar become identifiers and C#
	// filenames. The generated attribute drops underscores.
	first := strings.trim_left(q.plan.name, "_")
	if first == "" || first[0] >= '0' && first[0] <= '9' {
		return q, "the shader quality name must start with a letter"
	}
	for c in transmute([]byte)q.plan.name {
		if !hlsl.is_ident_char(c) {
			return q, "the shader quality name can contain only letters, digits and underscores"
		}
	}
	if m, ok := request.mode.?; ok {
		q.plan.mode = m
	}
	if sq.specialized(&q.program.units[0]) && q.plan.mode != .Attribute {
		if request.mode != nil {
			append(&q.notes, fmt.aprintf("%s uses Slang: its tier is a specialized attribute, not a dynamic combo.", filepath.base(q.shader)))
		}
		q.plan.mode = .Attribute
	}
	if f, ok := request.follow.?; ok {
		q.plan.follow = f
	}
	if request.output != "" {
		q.plan.output = filepath.base(request.output)
	}
	for set in request.sets {
		found := false
		for &p in q.plan.parts {
			if p.id == set.id {
				p.values = set.values
				found = true
			}
		}
		if !found {
			return q, fmt.aprintf("--set %s: the shader has no part of that name (%s)", set.id, part_names(q.plan))
		}
	}
	if q.plan.output == "" || strings.contains_any(q.plan.output, "/\\:") || !strings.equal_fold(filepath.ext(q.plan.output), filepath.ext(q.shader)) {
		return q, fmt.aprintf("the tiered shader must be a %s file beside the source, not %s", filepath.ext(q.shader), q.plan.output)
	}
	q.output = path_join({filepath.dir(q.shader), q.plan.output})
	if strings.equal_fold(q.output, q.shader) || s.files.same(q.output, q.shader) {
		return q, fmt.aprintf("the output %s would replace the shader itself: give another name with --to", q.plan.output)
	}

	// The bench's results, compared with High's picture.
	q.bench_folder = bench_folder(&q)
	read_bench_results(s, &q)
	if request.tune {
		if !q.has_bench {
			return q, fmt.aprintf("--tune needs the bench's results in %s: run the bench in s&box first (Editor menu toolgun → Measure %s levels, in play mode)", q.bench_folder, q.plan.shader)
		}
		q.tuned, q.settled = sq.tune(&q.plan, &q.bench)
	}
	problems := sq.check_plan(q.plan)
	if len(problems) > 0 {
		return q, strings.join(problems[:], "\n")
	}
	q.costs = sq.tier_costs(&q.program, &q.analysis, q.plan)
	find_materials(s, &q)

	if !request.write && !request.tune && !request.bench && !request.materials {
		return q, ""
	}
	if len(q.analysis.parts) == 0 {
		append(&q.notes, "Nothing in the shader changes by tier, so nothing was written.")
		return q, ""
	}
	if !q.program.units[0].vfx && !sq.specialized(&q.program.units[0]) {
		return q, fmt.aprintf("%s: open a Slang surface, post-process, graphics pass, compute shader or legacy VFX shader to write tiers", filepath.base(q.shader))
	}
	if e := write_outputs(s, &q, request); e != "" {
		return q, e
	}
	return q, ""
}

@(private = "file")
part_names :: proc(plan: sq.Plan) -> string {
	names := make([dynamic]string, context.temp_allocator)
	for p in plan.parts {
		append(&names, p.id)
	}
	if len(names) == 0 {
		return "it has none"
	}
	return strings.join(names[:], ", ", context.temp_allocator)
}

// The project folder above a file: the nearest folder with a .sbproj.
project_above :: proc(s: Services, path: string) -> string {
	dir := filepath.dir(path)
	for depth := 0; depth < 32; depth += 1 {
		if entries, ok := s.files.list_directory(dir, context.temp_allocator); ok {
			for e in entries {
				if e.kind == .File && strings.has_suffix(strings.to_lower(e.name, context.temp_allocator), ".sbproj") {
					return strings.clone(dir)
				}
			}
		}
		parent := filepath.dir(dir)
		if parent == dir {
			break
		}
		dir = parent
	}
	return ""
}

@(private = "file")
read_graph :: proc(s: Services, q: ^Shader_Quality, path: string) -> string {
	data, ok := s.files.read_file(path, context.allocator)
	if !ok {
		return fmt.aprintf("%s could not be read", path)
	}
	graph, e := shadergraph.read(string(data))
	if e != "" {
		return fmt.aprintf("%s: %s", filepath.base(path), e)
	}
	subgraphs := make(map[string]shadergraph.Graph, context.temp_allocator)
	pending := make([dynamic]shadergraph.Graph, context.temp_allocator)
	append(&pending, graph)
	project := project_above(s, path)
	for len(pending) > 0 && len(subgraphs) < 64 {
		g := pop(&pending)
		for n in g.nodes {
			if n.subgraph == "" {
				continue
			}
			if _, seen := subgraphs[n.subgraph]; seen {
				continue
			}
			candidates := [?]string{path_join({filepath.dir(path), filepath.base(n.subgraph)}, context.temp_allocator), project != "" ? path_join({project, "Assets", n.subgraph}, context.temp_allocator) : "", path_join({filepath.dir(path), n.subgraph}, context.temp_allocator)}
			subgraphs[n.subgraph] = {}
			for c in candidates {
				if c == "" {
					continue
				}
				if sub_data, sub_ok := s.files.read_file(c, context.allocator); sub_ok {
					if sub, sub_e := shadergraph.read(string(sub_data)); sub_e == "" {
						subgraphs[n.subgraph] = sub
						append(&pending, sub)
						break
					}
				}
			}
		}
	}
	q.graph_counts, q.graph_taps = sq.graph_costs(graph, subgraphs)
	return ""
}

// Reads the shader and, breadth first, what it includes: from the including
// file's folder, the project's shaders, then the install's.
@(private = "file")
read_program :: proc(s: Services, q: ^Shader_Quality, engine: string) -> string {
	data, ok := s.files.read_file(q.shader, context.allocator)
	if !ok {
		return fmt.aprintf("%s could not be read", q.shader)
	}
	append(&q.program.units, hlsl.parse(string(data), q.shader))
	roots := make([dynamic]string, context.temp_allocator)
	if q.project != "" {
		append(&roots, path_join({q.project, "Assets", "shaders"}, context.temp_allocator), path_join({q.project, "Assets"}, context.temp_allocator))
	}
	if engine != "" {
		append(&roots, path_join({engine, "core", "shaders"}, context.temp_allocator))
		addons := path_join({engine, "addons"}, context.temp_allocator)
		if entries, listed := s.files.list_directory(addons, context.temp_allocator); listed {
			for e in entries {
				if e.kind == .Directory {
					append(&roots, path_join({addons, e.name, "Assets", "shaders"}, context.temp_allocator))
				}
			}
		}
	}
	seen := make(map[string]bool, context.temp_allocator)
	seen[q.shader] = true
	for i := 0; i < len(q.program.units) && len(q.program.units) < 200; i += 1 {
		from := filepath.dir(q.program.units[i].path)
		includes := q.program.units[i].includes
		for inc in includes {
			name := strings.trim_prefix(inc.path, "./")
			found := ""
			candidates := make([dynamic]string, context.temp_allocator)
			append(&candidates, path_join({from, name}, context.temp_allocator))
			for r in roots {
				append(&candidates, path_join({r, name}, context.temp_allocator))
			}
			for c in candidates {
				if s.files.kind(c) == .File {
					found = c
					break
				}
			}
			if found == "" {
				known := false
				for m in q.program.missing {
					known ||= m == inc.path
				}
				if !known {
					append(&q.program.missing, strings.clone(inc.path))
				}
				continue
			}
			if seen[found] {
				continue
			}
			seen[found] = true
			text, read := s.files.read_file(found, context.allocator)
			if !read {
				continue
			}
			append(&q.program.units, hlsl.parse(string(text), strings.clone(found)))
		}
	}
	// The shader's own includes take tiers: the project's (or, outside a
	// project, those beside the shader), never the install's.
	for u, i in q.program.units {
		inside := q.project != "" ? domain.path_inside(u.path, q.project) : domain.path_inside(u.path, filepath.dir(q.shader))
		if engine != "" && domain.path_inside(u.path, engine) {
			inside = false
		}
		append(&q.program.own, i == 0 || inside)
	}
	return ""
}

// Where the bench writes: the project's .toolgun folder, else beside the shader.
@(private = "file")
bench_folder :: proc(q: ^Shader_Quality) -> string {
	stem := filepath.stem(q.shader)
	if q.project != "" {
		return path_join({q.project, ".toolgun", "shader-quality", stem})
	}
	return path_join({filepath.dir(q.shader), fmt.tprintf(".%s-quality-bench", stem)})
}

@(private = "file")
read_bench_results :: proc(s: Services, q: ^Shader_Quality) {
	data, ok := s.files.read_file(path_join({q.bench_folder, sq.BENCH_FILE}, context.temp_allocator), context.allocator)
	if !ok {
		return
	}
	bench, e := sq.read_bench(string(data))
	if e != "" {
		append(&q.notes, fmt.aprintf("The bench's results could not be read: %s", e))
		return
	}
	q.bench = bench
	q.has_bench = true
	high := sq.bench_case(&q.bench, 3)
	if high == nil {
		return
	}
	reference, has_reference := bench_image(s, q.bench_folder, high.image)
	if !has_reference {
		append(&q.notes, fmt.aprintf("The bench's High picture %s could not be read.", high.image))
		return
	}
	for &c in q.bench.cases {
		if img, has := bench_image(s, q.bench_folder, c.image); has {
			c.diff = sq.compare(reference, img)
		}
	}
}

bench_image :: proc(s: Services, folder, name: string, allocator := context.allocator) -> (img: sq.Image, ok: bool) {
	if name == "" {
		return
	}
	data, read := s.files.read_file(path_join({folder, name}, context.temp_allocator), context.temp_allocator)
	if !read {
		return
	}
	decoded, decoded_ok := texture.decode(data, name, 8192, allocator)
	if !decoded_ok {
		return
	}
	return {decoded.width, decoded.height, decoded.pixels}, true
}

// Only change the shader value, not a comment, a parameter, or a different
// shader with the same basename. Offsets are bytes of the original text.
@(private = "file")
tier_material :: proc(text, shader, output: string, write: bool) -> (patched: string, found: bool) {
	facts: ac.File_Facts
	ac.read_text_facts(text, .Kv1, "vmat", {}, &facts, context.temp_allocator)
	if facts.parse_error != "" {
		return text, false
	}
	at := 0
	b: strings.Builder
	for ref in facts.refs {
		if !strings.equal_fold(ref.key, "shader") || ref.offset < 0 {
			continue
		}
		path, _ := ac.normalize_reference(ref.text)
		if !strings.equal_fold(path, shader) && !strings.equal_fold(path, filepath.base(shader)) {
			continue
		}
		if !write {
			return text, true
		}
		if !found {
			b = strings.builder_make(context.temp_allocator)
		}
		found = true
		at_end := ref.offset + ref.length
		name_start := ref.offset + max(strings.last_index_byte(ref.text, '/'), strings.last_index_byte(ref.text, '\\')) + 1
		strings.write_string(&b, text[at:name_start])
		strings.write_string(&b, output)
		at = at_end
	}
	if !found {
		return text, false
	}
	strings.write_string(&b, text[at:])
	return strings.to_string(b), true
}

// The project's .vmat files that use the shader as written.
@(private = "file")
find_materials :: proc(s: Services, q: ^Shader_Quality) {
	if q.project == "" {
		return
	}
	name := asset_path(q, q.shader)
	walk :: proc(s: Services, q: ^Shader_Quality, dir, name: string, depth: int) {
		if depth > 12 {
			return
		}
		entries, ok := s.files.list_directory(dir, context.temp_allocator)
		if !ok {
			return
		}
		for e in entries {
			if e.link {
				continue
			}
			full := path_join({dir, e.name}, context.temp_allocator)
			if e.kind == .Directory && e.name[0] != '.' {
				walk(s, q, full, name, depth + 1)
			} else if e.kind == .File && strings.has_suffix(strings.to_lower(e.name, context.temp_allocator), ".vmat") {
				data, read := s.files.read_file(full, context.temp_allocator)
				if !read {
					continue
				}
				if _, found := tier_material(string(data), name, "", false); found {
					append(&q.materials, strings.clone(full))
				}
			}
		}
	}
	walk(s, q, path_join({q.project, "Assets"}, context.temp_allocator), name, 0)
}

// The path s&box loads an asset by: relative to the project's Assets.
@(private = "file")
asset_path :: proc(q: ^Shader_Quality, path: string) -> string {
	if q.project != "" {
		assets := path_join({q.project, "Assets"}, context.temp_allocator)
		if rel, err := filepath.rel(assets, path, context.temp_allocator); err == nil && !strings.has_prefix(rel, "..") {
			out, _ := strings.replace_all(rel, "\\", "/")
			return out
		}
	}
	return filepath.base(path)
}

@(private = "file")
write_outputs :: proc(s: Services, q: ^Shader_Quality, request: Shader_Quality_Request) -> string {
	units := q.program.units[:]
	editable := make([]bool, len(units), context.temp_allocator)
	renamed := make([]string, len(units), context.temp_allocator)
	editable[0] = true
	for u, i in units {
		if i == 0 {
			continue
		}
		// The project's own includes (or ones beside the shader) take tiers; the engine's stay.
		inside := sq.is_own(&q.program, i)
		editable[i] = inside
		if inside {
			ext := filepath.ext(u.path)
			renamed[i] = strings.concatenate({u.path[:len(u.path) - len(ext)], "_quality", ext})
		}
	}
	generated, gen_notes := sq.generate(&q.program, &q.analysis, q.plan, editable, renamed)
	append(&q.notes, ..gen_notes[:])
	if q.project != "" {
		if reason := protected(s, path_join({q.project, "Code", "ShaderQuality"}, context.temp_allocator), request.engine); reason != "" {
			return reason
		}
	}
	targets := make(map[string]bool, len(generated), context.temp_allocator)
	for g in generated {
		target := g.unit == 0 ? q.output : renamed[g.unit]
		if reason := protected(s, target, request.engine); reason != "" {
			return reason
		}
		key := strings.to_lower(target, context.temp_allocator)
		if targets[key] {
			return fmt.aprintf("two tiered files would both write %s", target)
		}
		targets[key] = true
		for u in units {
			if strings.equal_fold(target, u.path) || s.files.same(target, u.path) {
				return fmt.aprintf("the tiered file %s would replace the source %s", target, u.path)
			}
		}
	}
	for g in generated {
		target := g.unit == 0 ? q.output : renamed[g.unit]
		if !s.files.write_file(target, transmute([]byte)g.text) {
			return fmt.aprintf("could not write %s", target)
		}
		append(&q.written, target)
	}
	if !s.files.write_file(q.sidecar, transmute([]byte)sq.write_sidecar(q.plan)) {
		return fmt.aprintf("could not write %s", q.sidecar)
	}
	append(&q.written, q.sidecar)
	if q.project == "" {
		append(&q.notes, "No .sbproj above the shader: the C# that sets the tier was not written (give --project).")
		return ""
	}
	names := sq.names_of(q.plan.name, context.temp_allocator)
	code := path_join({q.project, "Code", "ShaderQuality"}, context.temp_allocator)
	if !s.files.make_directory(code) {
		return fmt.aprintf("could not make %s", code)
	}
	write :: proc(s: Services, q: ^Shader_Quality, path, text: string) -> string {
		if !s.files.write_file(path, transmute([]byte)text) {
			return fmt.aprintf("could not write %s", path)
		}
		append(&q.written, strings.clone(path))
		return ""
	}
	if e := write(s, q, path_join({code, fmt.tprintf("%s.cs", names.attribute)}, context.temp_allocator), sq.glue_class(q.plan)); e != "" {
		return e
	}
	effect := ""
	switch q.analysis.kind {
	case .Post_Process, .Ui, .Compute:
		patch_error: string
		effect, patch_error = patch_post_process(s, q)
		if patch_error != "" {
			return patch_error
		}
		if effect != "" {
			break
		}
		// A post process the project doesn't draw yet gets a component, as the
		// tutorial's; it blits with the frame, so only a shader reading the
		// frame (ColorBuffer) can be drawn that way. Another (a UI pass such as
		// hud_glow, fed its own texture) is drawn by code of its own.
		if !reads_frame(&q.program) {
			append(&q.notes, fmt.aprintf("%s doesn't read the frame (ColorBuffer), so no post process was written for it: where your code draws it, load %s and call %s.Apply( attributes ) on the attributes it draws with (a CommandList's Attributes).", filepath.base(q.shader), asset_path(q, q.output), names.attribute))
			break
		}
		class := strings.trim_suffix(names.attribute, "Quality")
		effect = fmt.aprintf("%sEffect", class)
		if e := write(s, q, path_join({code, fmt.tprintf("%s.cs", effect)}, context.temp_allocator), sq.glue_effect(q.plan, asset_path(q, q.output))); e != "" {
			return e
		}
	case .Material, .Sky, .Water:
		if e := write(s, q, path_join({code, fmt.tprintf("%sSystem.cs", names.attribute)}, context.temp_allocator), sq.glue_system(q.plan)); e != "" {
			return e
		}
	}
	if request.bench {
		editor := path_join({q.project, "Editor", "ShaderQuality"}, context.temp_allocator)
		if !s.files.make_directory(editor) {
			return fmt.aprintf("could not make %s", editor)
		}
		if e := write(s, q, path_join({editor, fmt.tprintf("%sBench.cs", names.attribute)}, context.temp_allocator), sq.glue_bench(q.plan, q.bench_folder, effect)); e != "" {
			return e
		}
	}
	if request.materials {
		from := asset_path(q, q.shader)
		for m in q.materials {
			data, ok := s.files.read_file(m, context.temp_allocator)
			if !ok {
				return fmt.aprintf("could not read %s", m)
			}
			if text, found := tier_material(string(data), from, q.plan.output, true); found {
				if e := write(s, q, m, text); e != "" {
					return e
				}
			}
		}
	}
	return ""
}

// Whether the shader reads the frame as a post process does: a texture with
// the attribute ColorBuffer, which BlitMode.WithBackbuffer fills.
@(private = "file")
reads_frame :: proc(program: ^sq.Program) -> bool {
	for u in program.units {
		if u.slang == .Post {
			for call in u.calls {
				if call.object != "" && (call.name == "Scene" || call.name == "SceneColor") {
					return true
				}
			}
		}
		for a in u.attributes {
			if a.key == "ColorBuffer" {
				return true
			}
		}
	}
	return false
}

// The C# in the project's Code that draws the shader as a post process: its
// shader path becomes the tiered one, and its Render sets the tier first.
// Returns the component's class, or "" when none was found.
@(private = "file")
patch_post_process :: proc(s: Services, q: ^Shader_Quality) -> (class, error: string) {
	from := asset_path(q, q.shader)
	to := asset_path(q, q.output)
	walk :: proc(s: Services, q: ^Shader_Quality, dir, from, to: string, class, error: ^string, depth: int) {
		if depth > 12 {
			return
		}
		entries, ok := s.files.list_directory(dir, context.temp_allocator)
		if !ok {
			return
		}
		for e in entries {
			if e.link {
				continue
			}
			full := path_join({dir, e.name}, context.temp_allocator)
			if e.kind == .Directory && e.name != "ShaderQuality" && e.name[0] != '.' {
				walk(s, q, full, from, to, class, error, depth + 1)
				if error^ != "" {
					return
				}
				continue
			}
			if e.kind != .File || !strings.has_suffix(e.name, ".cs") {
				continue
			}
			data, read := s.files.read_file(full, context.temp_allocator)
			if !read {
				continue
			}
			source := string(data)
			if !strings.contains(source, fmt.tprintf("\"%s\"", from)) && !strings.contains(source, fmt.tprintf("\"%s\"", to)) {
				continue
			}
			text, _ := strings.replace_all(source, fmt.tprintf("\"%s\"", from), fmt.tprintf("\"%s\"", to), context.temp_allocator)
			patched, changed, has_render := sq.patch_render(text, q.plan, context.temp_allocator)
			if !has_render {
				continue
			}
			if changed || patched != source {
				if !s.files.write_file(full, transmute([]byte)patched) {
					error^ = fmt.aprintf("could not write %s", full)
					return
				}
				append(&q.written, strings.clone(full))
			}
			if at := strings.index(source, "class "); at >= 0 {
				rest := source[at + len("class "):]
				end := 0
				for end < len(rest) && hlsl.is_ident_char(rest[end]) {
					end += 1
				}
				class^ = strings.clone(rest[:end])
			}
		}
	}
	walk(s, q, path_join({q.project, "Code"}, context.temp_allocator), from, to, &class, &error, 0)
	return
}

// Joins path parts with the system's separator.
@(private = "file")
path_join :: proc(parts: []string, allocator := context.allocator) -> string {
	joined, _ := filepath.join(parts, allocator)
	return joined
}
