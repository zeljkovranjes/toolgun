// Gibs: a model cut into closed pieces that fall apart. Each style
// divides space into convex cells (Glass: cracks out from the impact point
// and rings around it, through the pane; Wood: Voronoi cells drawn out along
// the grain; Stone: Voronoi cells; Metal: few of them, through hollow walls)
// and every part of the model (fracture_solid.odin) is clipped to each cell
// (fracture_cut.odin). The cells fill space without overlapping, so the
// pieces put together are the model. What comes out of a cell too small, or
// one piece too many, is joined to the neighbour it shares most with. The
// same seed gives the same pieces on any number of threads.
package domain

import "core:fmt"
import "core:math"
import "core:mem"
import "core:mem/virtual"
import "core:slice"
import "core:strings"
import "core:sync"

Fracture_Style :: enum u8 {
	// Picked from the materials and the shape.
	Auto,
	Glass,
	Wood,
	Stone,
	Metal,
	// The model's own separate parts, none of them cut.
	Parts,
	// Only where slices cut it; more pieces than that break as stone does.
	Cuts,
}

FRACTURE_STYLE_NAMES := [Fracture_Style]string {
	.Auto  = "auto",
	.Glass = "glass",
	.Wood  = "wood",
	.Stone = "stone",
	.Metal = "metal",
	.Parts = "parts",
	.Cuts  = "cuts",
}

// Whether the model's separate parts break on their own.
Fracture_Parts :: enum u8 {
	Auto,
	On,
	Off,
}

FRACTURE_PARTS_NAMES := [Fracture_Parts]string {
	.Auto = "auto",
	.On   = "on",
	.Off  = "off",
}

// What becomes of a part the mesh leaves open.
Fracture_Openings :: enum u8 {
	// Closed when it has depth and the opening is its underside or small; a
	// sheet otherwise.
	Auto,
	Close,
	// Given a thickness.
	Sheet,
}

FRACTURE_OPENING_NAMES := [Fracture_Openings]string {
	.Auto  = "auto",
	.Close = "close",
	.Sheet = "sheet",
}

// Lengths are inches, points are in the model's space as s&box has it (Z up).
Fracture_Options :: struct {
	style:         Fracture_Style,
	parts:         Fracture_Parts,
	// Pieces wanted; 0 for the style's own number.
	count:         int,
	// 0 for pieces of even size, 1 for the widest mix.
	variation:     f32,
	// A piece shorter than this along its longest side is joined to a
	// neighbour; 0 for FRACTURE_SMALLEST of the model's size.
	smallest:      f32,
	seed:          int,
	// Where it is hit; the middle when not set.
	impact:        Maybe([3]f32),
	// Along the wood's fibres; each part's longest side when not set.
	grain:         Maybe([3]f32),
	// How uneven the inside faces are (0 flat, 1 very), and how finely that
	// is modelled (0 to 4).
	rough:         f32,
	detail:        int,
	openings:      Fracture_Openings,
	// What a sheet without thickness is given; 0 for a hundredth of the size.
	thickness:     f32,
	// The walls of a solid part cut as hollow: 0 leaves it solid, under 0
	// hollows metal and glass that is not a pane.
	wall:          f32,
	// Inches of inside face one repeat of the inside texture covers.
	inside_size:   f32,
	// Pieces that hold at least this share of the model break again into
	// second_count each; 0 for no second break.
	second_count:  int,
	second_share:  f32,
	// What the model is made of when its materials do not say: the surfaces
	// of its own collision, then its file's name.
	surfaces:      []string,
	name:          string,
	threads:       int,
	// Cuts at chosen places, made one after the other before the styles
	// break what they leave; no piece reaches across one.
	slices:        []Fracture_Slice,
	// What the model's bones move, for the slices that take off a limb.
	skin:          Fracture_Skin,
	// Parts that break in a way of their own.
	choices:       []Fracture_Choice,
}

FRACTURE_DEFAULTS :: Fracture_Options {
	variation    = 0.5,
	seed         = 1,
	rough        = 0.4,
	detail       = 2,
	wall         = -1,
	inside_size  = 32,
	second_share = 0.05,
}

FRACTURE_SMALLEST :: f32(0.04)
FRACTURE_MOST_PIECES :: 500

FRACTURE_STYLE_COUNT := [Fracture_Style]int {
	.Auto  = 16,
	.Glass = 28,
	.Wood  = 16,
	.Stone = 16,
	.Metal = 8,
	.Parts = 24,
	.Cuts  = 1,
}

Fracture_Piece :: struct {
	// The model's own surface with its materials, then the inside faces: a
	// part whose material is len(materials) + the style that cut them.
	mesh:         Mesh,
	style:        Fracture_Style,
	// The material most of its outside has, -1 for none.
	material:     int,
	// Cubic and square inches.
	volume:       f64,
	outside_area: f64,
	inside_area:  f64,
	lo, hi:       [3]f32,
	// The part between the slices it is of, and that part's choice, -1 for
	// none.
	section:      int,
	choice:       int,
	// What it breaks into when it breaks again.
	pieces:       []Fracture_Piece,
}

Fracture_Result :: struct {
	pieces:   []Fracture_Piece,
	// The style used (the commonest, when parts have their own) and why.
	style:    Fracture_Style,
	reason:   string,
	// Whether the model's parts were cut one by one, and how many it has.
	by_parts: bool,
	parts:    int,
	// Of the model as closed: what the pieces have to add up to.
	volume:   f64,
	diagonal: f32,
	// The size below which a piece was joined to another.
	smallest: f32,
	// Where it was hit.
	impact:   [3]f32,
	// The parts the slices leave, and what each slice did.
	sections: []Fracture_Section,
	sliced:   []Fracture_Sliced,
	notes:    []string,
	error:    string,
}

// A piece's length along its longest side.
fracture_size :: proc(p: Fracture_Piece) -> f32 {
	d := p.hi - p.lo
	return max(d.x, d.y, d.z)
}

// ---- styles ---------------------------------------------------------------------------------

// The style a surface breaks in: sheets of plastic, card and cloth come apart
// in plates as metal does.
fracture_surface_style :: proc(surface: string) -> (style: Fracture_Style, known: bool) {
	switch surface {
	case "glass":
		return .Glass, true
	case "wood", "wood.sheet":
		return .Wood, true
	case "concrete", "ceramic", "dirt", "water":
		return .Stone, true
	case "metal", "metal.sheet", "plastic", "plastic.sheet", "cardboard", "rubber", "fabric":
		return .Metal, true
	}
	return .Stone, false
}

// The style for a part, and why: by its material's name, then the model's own
// surfaces, then the file's and the mesh's names.
@(private = "file")
fracture_style_of :: proc(material: int, materials: []Material, mesh: string, o: Fracture_Options) -> (style: Fracture_Style, why: string, known: bool) {
	word: string
	if material >= 0 && material < len(materials) {
		word = surface_guess(materials[material].name)
		if style, known = fracture_surface_style(word); known {
			return style, fmt.tprintf("the material %s reads as %s", materials[material].name, word), true
		}
	}
	for surface in o.surfaces {
		if style, known = fracture_surface_style(surface); known {
			return style, fmt.tprintf("its collision is of %s", surface), true
		}
	}
	for name in ([2]string{o.name, mesh}) {
		word = surface_guess(name)
		if style, known = fracture_surface_style(word); known {
			return style, fmt.tprintf("the name %s reads as %s", name, word), true
		}
	}
	return .Stone, "", false
}

// ---- building -------------------------------------------------------------------------------

// A set of parts divided by one set of cells.
@(private)
Frac_Domain :: struct {
	solids:     []int,
	style:      Fracture_Style,
	count:      int,
	// The number of cells tried, which count is reached with.
	wanted:     int,
	grain:      [3]f64,
	// A glass pane: the axis through it.
	pane:       bool,
	axis:       [3]f64,
	impact:     [3]f64,
	impact_set: bool,
	samples:    [][3]f64,
	// Voronoi cells by their sites, or a pane's by their planes.
	sites:      [][3]f64,
	planes:     [][]Frac_Plane,
	first:      int,
	seed:       u64,
	section:    int,
	choice:     int,
}

@(private)
Frac_Plane :: struct {
	n:       [3]f64,
	d:       f64,
	key:     i32,
	on_kept: bool,
}

// What a cell cuts out of a part, in one connected bit.
@(private)
Frac_Bit :: struct {
	domain, solid, cell: int,
	chain:               Frac_Chain,
	volume:              f64,
	lo, hi:              [3]f64,
	regions:             []Frac_Region,
	// Each triangle's region, -1 for none.
	region:              []i32,
}

// A connected cut against one cell.
@(private)
Frac_Region :: struct {
	key:    i32,
	area:   f64,
	centre: [3]f64,
}

@(private)
Frac_Random :: struct {
	state: u64,
}

@(private)
frac_next :: proc "contextless" (r: ^Frac_Random) -> f64 {
	r.state += 0x9e3779b97f4a7c15
	z := r.state
	z = (z ~ z >> 30) * 0xbf58476d1ce4e5b9
	z = (z ~ z >> 27) * 0x94d049bb133111eb
	return f64((z ~ z >> 31) >> 11) / f64(1 << 53)
}

// Wood thicker than this every way is not solid, inches.
@(private = "file")
FRAC_BEAM :: 12.0

// How much shorter the grain's direction counts when wood is divided.
@(private = "file")
FRAC_GRAIN :: 0.2

// Cuts meshes (the model's space, scale inches a unit) into pieces.
fracture_build :: proc(meshes: []Mesh, materials: []Material, scale: f32, options: Fracture_Options, allocator := context.allocator) -> (result: Fracture_Result) {
	context.allocator = allocator
	o := options
	o.count = clamp(o.count, 0, FRACTURE_MOST_PIECES)
	o.variation = clamp(o.variation, 0, 1)
	o.rough = clamp(o.rough, 0, 1)
	o.detail = clamp(o.detail, 0, 4)
	o.inside_size = o.inside_size > 0 ? o.inside_size : FRACTURE_DEFAULTS.inside_size
	threads := o.threads > 0 ? o.threads : rig_cpu_count
	notes := make([dynamic]string)

	// Everything but the result lives here.
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil {
		result.error = "out of memory"
		return
	}
	defer virtual.arena_destroy(&arena)
	scratch := virtual.arena_allocator(&arena)
	shared: mem.Mutex_Allocator
	mem.mutex_allocator_init(&shared, allocator)

	solids: []Frac_Solid
	source: Frac_Source
	{
		context.temp_allocator, context.allocator = scratch, scratch
		made := make([dynamic]string)
		solids, source = frac_solids(meshes, materials, scale, o, &made)
		for n in made {
			append(&notes, strings.clone(n, allocator))
		}
	}
	if len(solids) == 0 {
		result.error, result.notes = "the model has no surface to cut", notes[:]
		return
	}
	result.parts = len(solids)
	result.diagonal = f32(source.diagonal)
	smallest := f64(o.smallest > 0 ? o.smallest : FRACTURE_SMALLEST * f32(source.diagonal))
	result.smallest = f32(smallest)
	impact := (source.lo + source.hi) / 2
	if p, set := o.impact.?; set {
		impact = frac_wide(p)
	}
	result.impact = frac_narrow(impact)

	// A style for each part, and whether the parts break one by one.
	styles := make([]Fracture_Style, len(solids), scratch)
	area: [Fracture_Style]f64
	reasons: [Fracture_Style]string
	large := 0
	for s, i in solids {
		style, why, known := fracture_style_of(s.material, materials, s.name, o)
		styles[i] = style
		area[style] += s.area
		if known && reasons[style] == "" {
			reasons[style] = why
		}
		if hull_length(s.hi - s.lo) > 0.08 * source.diagonal {
			large += 1
		}
	}
	main := Fracture_Style.Stone
	for a, s in area {
		if a > area[main] {
			main = s
		}
	}
	mixed := false
	for a, s in area {
		mixed ||= s != main && a > 0.02 * area[main]
	}
	by_parts := o.parts == .On || o.style == .Parts
	if o.parts == .Auto && o.style != .Parts {
		style := o.style == .Auto ? main : o.style
		by_parts = len(solids) > 1 && style != .Cuts && (o.style == .Auto && mixed || large >= 3 && style != .Glass || len(o.choices) > 0 && len(o.slices) == 0)
	}
	reason: string
	if o.style == .Auto {
		if reasons[main] != "" {
			reason = fmt.tprintf("%s, because %s", fracture_style_label(main), reasons[main])
		} else {
			reason = fmt.tprintf("%s, because neither its materials nor its name say what it is made of", fracture_style_label(main))
		}
		if by_parts && mixed {
			reason = fmt.tprintf("%s; its %d parts break one by one, each as its own material does", reason, len(solids))
		} else if by_parts {
			reason = fmt.tprintf("%s; its %d separate parts break one by one", reason, len(solids))
		}
	} else {
		main = o.style
		for &s in styles {
			s = main
		}
		reason = by_parts && main != .Parts ? fmt.tprintf("%s, as chosen; its %d separate parts break one by one", fracture_style_label(main), len(solids)) : fmt.tprintf("%s, as chosen", fracture_style_label(main))
	}
	if !by_parts {
		for &s in styles {
			s = main
		}
	}
	result.style, result.by_parts = main, by_parts
	result.reason = strings.clone(reason)

	// Solid metal and glass are cut as the shells they stand for.
	hollowed := 0
	wall := f64(o.wall)
	if o.wall != 0 {
		thin := o.wall > 0 ? wall : clamp(source.diagonal * 0.012, 0.08, 0.6)
		wall = thin
		for &s, i in solids {
			context.temp_allocator, context.allocator = scratch, scratch
			pane, _, _ := frac_shape(solids, {i})
			if s.hollow || 2 * s.volume / s.area < 3 * thin {
				continue
			}
			if o.wall < 0 {
				// Metal and glass are shells, and so is anything of wood too
				// thick to be a board or a beam: a crate, a cupboard.
				d := s.hi - s.lo
				boxy := styles[i] == .Wood && min(d.x, d.y, d.z) > FRAC_BEAM
				if !boxy && (styles[i] != .Metal && styles[i] != .Glass || pane) {
					continue
				}
			}
			before := s
			s.chain.points = slice.clone_to_dynamic(s.chain.points[:])
			s.chain.tris = slice.clone_to_dynamic(s.chain.tris[:])
			frac_thicken(&s.chain, thin, false)
			frac_measure(&s)
			if s.volume < 0.02 * before.volume || s.volume > before.volume {
				s = before
				continue
			}
			for &t in s.chain.tris {
				t.solid = i32(i)
			}
			s.hollow = true
			hollowed += 1
		}
		if hollowed > 0 {
			append(&notes, fmt.aprintf("%d solid part%s cut as hollow, with walls %.3g in thick", hollowed, hollowed == 1 ? " is" : "s are", thin))
		}
	}
	for s in solids {
		result.volume += s.volume
	}

	// The parts by the cells that cut them.
	domains := make([dynamic]Frac_Domain, scratch)
	total := o.count > 0 ? o.count : FRACTURE_STYLE_COUNT[main]
	if len(o.slices) > 0 || len(o.choices) > 0 {
		result.sliced = make([]Fracture_Sliced, len(o.slices))
		sections := make([dynamic]Frac_Section, scratch)
		{
			context.temp_allocator, context.allocator = scratch, scratch
			if by_parts {
				for s, i in solids {
					one := make([dynamic]int)
					append(&one, i)
					append(&sections, Frac_Section{s.name, "", -1, one, -1, styles[i]})
				}
			} else {
				every := make([dynamic]int)
				for i in 0 ..< len(solids) {
					append(&every, i)
				}
				append(&sections, Frac_Section{"", "", -1, every, -1, main})
			}
			parted := slice.clone_to_dynamic(solids)
			frac_slice(&source, &parted, &sections, o.slices, o.skin, result.sliced)
			solids = parted[:]
			for c, i in o.choices {
				if at := frac_section_at(solids, sections[:], frac_wide(c.at)); at >= 0 {
					sections[at].choice = i
				}
			}
		}
		result.sections = make([]Fracture_Section, len(sections))
		volumes := make([]f64, len(sections), scratch)
		whole: f64
		for section, k in sections {
			lo, hi: [3]f64 = math.F64_MAX, -math.F64_MAX
			for i in section.solids {
				volumes[k] += solids[i].volume
				for a in 0 ..< 3 {
					lo[a], hi[a] = min(lo[a], solids[i].lo[a]), max(hi[a], solids[i].hi[a])
				}
			}
			whole += volumes[k]
			result.sections[k] = {strings.clone(section.name), strings.clone(section.bone), section.from, frac_narrow(lo), frac_narrow(hi), section.choice}
		}
		shared_count := total
		total = 0
		for section, k in sections {
			style := main
			if by_parts && o.style == .Auto {
				style = section.style
			}
			share := max(1, int(math.round(f64(shared_count) * volumes[k] / max(whole, 1e-300))))
			if section.choice >= 0 {
				c := o.choices[section.choice]
				if c.style != .Auto && c.style != style {
					style = c.style
					// A way of its own comes with that way's number.
					share = o.count > 0 ? share : FRACTURE_STYLE_COUNT[style]
				}
				share = c.count > 0 ? min(c.count, FRACTURE_MOST_PIECES) : share
			}
			if style == .Parts {
				for i in section.solids {
					list := make([]int, 1, scratch)
					list[0] = i
					append(&domains, Frac_Domain{solids = list, style = style, count = 1, section = k, choice = section.choice})
				}
				total += len(section.solids)
				continue
			}
			append(&domains, Frac_Domain{solids = section.solids[:], style = style, count = share, section = k, choice = section.choice})
			total += share
		}
		total = max(total, len(sections))
	} else if by_parts {
		each := frac_shares(solids, main == .Parts ? 0 : total, scratch)
		if o.count == 0 {
			sum := 0
			for n in each {
				sum += n
			}
			total = min(sum, 2 * total)
		}
		for _, i in solids {
			list := make([]int, 1, scratch)
			list[0] = i
			n := each[i]
			if o.count == 0 && styles[i] == .Glass && main != .Parts {
				// A pane in a frame still shatters.
				n = max(n, FRACTURE_STYLE_COUNT[.Glass])
				total += n - each[i]
			}
			append(&domains, Frac_Domain{solids = list, style = styles[i], count = main == .Parts ? 1 : n, choice = -1})
		}
	} else {
		list := make([]int, len(solids), scratch)
		for &x, i in list {
			x = i
		}
		append(&domains, Frac_Domain{solids = list, style = main, count = total, choice = -1})
	}
	total = min(total, FRACTURE_MOST_PIECES)
	for &d, i in domains {
		context.temp_allocator, context.allocator = scratch, scratch
		d.wanted = d.count
		d.seed = u64(o.seed) * 0x2545f4914f6cdd1d + u64(i) * 0x9e3779b97f4a7c15
		d.impact = impact
		_, d.impact_set = o.impact.?
		pane, thin, long := frac_shape(solids, d.solids)
		d.axis, d.grain = thin, long
		d.pane = pane && d.style == .Glass
		if g, set := o.grain.?; set && hull_length(frac_wide(g)) > 0 {
			d.grain = hull_normalize(frac_wide(g))
		}
	}
	context.allocator = allocator

	ctx := Frac_Context {
		solids   = solids,
		source   = &source,
		options  = &o,
		smallest = smallest,
		output   = mem.mutex_allocator(&shared),
		threads  = threads,
		materials = len(materials),
	}
	result.pieces = frac_break(&ctx, domains[:], total, main != .Parts)

	// Broken again: each large piece is a part of its own.
	if o.second_count > 1 {
		again := 0
		Second :: struct {
			ctx:    ^Frac_Context,
			pieces: []Fracture_Piece,
			chains: []Frac_Chain,
			o:      Fracture_Options,
			volume: f64,
			again:  int,
		}
		second := Second{&ctx, result.pieces, ctx.chains, o, result.volume, 0}
		parallel_for(len(result.pieces), parallel_workers(len(result.pieces), threads, 1), &second, proc(data: rawptr, worker, item: int) {
			s := (^Second)(data)
			p := &s.pieces[item]
			if p.volume < f64(s.o.second_share) * s.volume {
				return
			}
			arena: virtual.Arena
			if virtual.arena_init_growing(&arena) != nil {
				return
			}
			defer virtual.arena_destroy(&arena)
			context.allocator = virtual.arena_allocator(&arena)
			context.temp_allocator = context.allocator
			solid := Frac_Solid{chain = s.chains[item], hollow = true, material = p.material}
			for &t in solid.chain.tris {
				t.solid = 0
				// A slice's face stays one, with the texture laid out about it.
				if t.kind != .Slice {
					t.key = -1
				}
				if t.kind == .Cut {
					t.kind = .Wall
				}
			}
			frac_measure(&solid)
			solids := []Frac_Solid{solid}
			ctx := s.ctx^
			ctx.solids, ctx.threads = solids, 1
			// Its bits may be as small again beside it as it is beside the model.
			ctx.smallest = min(ctx.smallest, 0.5 * hull_length(solid.hi - solid.lo) / f64(max(s.o.second_count, 1)))
			// Shards, even of a pane: a shard has no point it was hit at.
			_, thin, long := frac_shape(solids, {0})
			d := Frac_Domain {
				solids = {0},
				style  = p.style == .Parts ? .Stone : p.style,
				section = p.section,
				choice = p.choice,
				count  = s.o.second_count,
				wanted = s.o.second_count,
				axis   = thin,
				grain  = long,
				impact = (solid.lo + solid.hi) / 2,
				seed   = u64(s.o.seed) * 0x2545f4914f6cdd1d + u64(item + 1) * 0xd1342543de82ef95,
			}
			if g, set := s.o.grain.?; set && hull_length(frac_wide(g)) > 0 {
				d.grain = hull_normalize(frac_wide(g))
			}
			domains := []Frac_Domain{d}
			pieces := frac_break(&ctx, domains, s.o.second_count, true)
			if len(pieces) > 1 {
				p.pieces = pieces
				sync.atomic_add(&s.again, 1)
			}
		})
		again = second.again
		if again == 0 {
			append(&notes, "no piece is large enough to break again: lower the share a piece must hold")
		}
	}
	frac_context_free(&ctx)
	if len(result.pieces) == 1 {
		append(&notes, "it stays one piece: nothing smaller is over the smallest piece allowed")
	}
	result.notes = notes[:]
	return
}

fracture_style_label :: proc(s: Fracture_Style) -> string {
	switch s {
	case .Auto:
		return "Auto"
	case .Glass:
		return "Glass"
	case .Wood:
		return "Wood"
	case .Stone:
		return "Stone"
	case .Metal:
		return "Metal"
	case .Parts:
		return "Parts"
	case .Cuts:
		return "Cuts"
	}
	return ""
}

// The box the parts fit best (along the model's axes, or along their own):
// whether that is a pane, its shortest axis and its longest.
@(private = "file")
frac_shape :: proc(solids: []Frac_Solid, list: []int) -> (pane: bool, thin, long: [3]f64) {
	cloud := make([dynamic][3]f64, context.temp_allocator)
	for i in list {
		append(&cloud, ..solids[i].chain.points[:])
	}
	best := math.F64_MAX
	for frame, k in ([2]matrix[3, 3]f64{1, principal_axes(cloud[:])}) {
		lo, hi: [3]f64 = math.F64_MAX, -math.F64_MAX
		for p in cloud {
			for a in 0 ..< 3 {
				x := hull_dot({frame[0, a], frame[1, a], frame[2, a]}, p)
				lo[a], hi[a] = min(lo[a], x), max(hi[a], x)
			}
		}
		e := hi - lo
		size := e.x * e.y * e.z * (k == 0 ? 0.97 : 1)
		if size >= best {
			continue
		}
		best = size
		a := e.x <= e.y && e.x <= e.z ? 0 : e.y <= e.z ? 1 : 2
		b := e.x >= e.y && e.x >= e.z ? 0 : e.y >= e.z ? 1 : 2
		if a == b {
			// A cube: any two axes do.
			b = 2
		}
		thin = {frame[0, a], frame[1, a], frame[2, a]}
		long = {frame[0, b], frame[1, b], frame[2, b]}
		pane = e[a] < 0.2 * e[3 - a - b]
	}
	return
}

// How many pieces each part is cut into of count: its share of the volume,
// one at least. Together they may be more than count; the smallest are joined.
@(private = "file")
frac_shares :: proc(solids: []Frac_Solid, count: int, allocator: mem.Allocator) -> []int {
	out := make([]int, len(solids), allocator)
	total: f64
	for s in solids {
		total += s.volume
	}
	for &n, i in out {
		n = max(1, int(math.round(f64(count) * solids[i].volume / max(total, 1e-300))))
	}
	return out
}

// ---- cells ----------------------------------------------------------------------------------

@(private)
Frac_Context :: struct {
	solids:    []Frac_Solid,
	source:    ^Frac_Source,
	options:   ^Fracture_Options,
	smallest:  f64,
	output:    mem.Allocator,
	threads:   int,
	materials: int,
	// The pieces' surfaces, for a second break; in arena.
	chains:    []Frac_Chain,
	arena:     virtual.Arena,
}

@(private)
frac_context_free :: proc(ctx: ^Frac_Context) {
	virtual.arena_destroy(&ctx.arena)
}

// Points spread over the parts' surface by area, each pushed a random way
// towards the surface across, so they lie in the parts.
@(private = "file")
frac_samples :: proc(ctx: ^Frac_Context, d: ^Frac_Domain, count: int, r: ^Frac_Random) -> [][3]f64 {
	Slot :: struct {
		upto:  f64,
		solid: int,
		tri:   int,
	}
	slots := make([dynamic]Slot, context.temp_allocator)
	total: f64
	trees := make([]Face_Bvh, len(d.solids), context.temp_allocator)
	for i, k in d.solids {
		c := ctx.solids[i].chain
		for t, j in c.tris {
			total += frac_area(c.points[:], t)
			append(&slots, Slot{total, k, j})
		}
		trees[k] = frac_tree(c)
	}
	out := make([][3]f64, count, context.temp_allocator)
	for &p in out {
		at := frac_next(r) * total
		lo, hi := 0, len(slots) - 1
		for lo < hi {
			mid := (lo + hi) / 2
			if slots[mid].upto < at {
				lo = mid + 1
			} else {
				hi = mid
			}
		}
		slot := slots[lo]
		c := ctx.solids[d.solids[slot.solid]].chain
		t := c.tris[slot.tri]
		x, y := frac_next(r), frac_next(r)
		if x + y > 1 {
			x, y = 1 - x, 1 - y
		}
		a, b, e := c.points[t.p[0]], c.points[t.p[1]], c.points[t.p[2]]
		p = a + (b - a) * x + (e - a) * y
		n := hull_normalize(hull_cross(b - a, e - a))
		across := frac_ray(&trees[slot.solid], p - n * 1e-6 * ctx.source.diagonal, -n, ctx.source.diagonal)
		if across < ctx.source.diagonal {
			p -= n * across * frac_next(r)
		}
	}
	return out
}

// Sites for Voronoi cells: each the furthest from the others of a few points
// drawn at random, fewer the more the sizes may vary; closer together near
// the impact point when there is one.
@(private = "file")
frac_sites :: proc(ctx: ^Frac_Context, d: ^Frac_Domain) {
	r := Frac_Random{d.seed}
	n := d.wanted
	pool := frac_samples(ctx, d, clamp(8 * n, 64, 4096), &r)
	n = min(n, len(pool))
	near := make([]f64, len(pool), context.temp_allocator)
	weight := make([]f64, len(pool), context.temp_allocator)
	reach := ctx.source.diagonal
	for p, i in pool {
		near[i] = math.F64_MAX
		weight[i] = d.impact_set ? 1 / (0.12 + hull_length(p - d.impact) / reach) : 1
	}
	tries := max(1, int(math.round(math.lerp(f64(24), 1, math.sqrt(f64(ctx.options.variation))))))
	sites := make([][3]f64, n, context.temp_allocator)
	for &site, k in sites {
		best, score := 0, -1.0
		for _ in 0 ..< (k == 0 && !d.impact_set ? 1 : tries) {
			i := min(int(frac_next(&r) * f64(len(pool))), len(pool) - 1)
			s := min(near[i], reach * reach) * weight[i] * weight[i]
			if s > score {
				best, score = i, s
			}
		}
		site = pool[best]
		near[best] = -1
		for p, i in pool {
			if near[i] >= 0 {
				q := frac_metric(d, p - site)
				near[i] = min(near[i], hull_dot(q, q))
			}
		}
	}
	d.sites = sites
}

// A distance in the space wood is divided in, where the grain counts less.
@(private = "file")
frac_metric :: #force_inline proc "contextless" (d: ^Frac_Domain, v: [3]f64) -> [3]f64 {
	if d.style != .Wood {
		return v
	}
	return v + d.grain * hull_dot(v, d.grain) * (FRAC_GRAIN - 1)
}

// A pane's cells: cracks running out from the impact point, crossed by rings
// that lie closer near it. Neighbours share their planes, so the cells fill
// the pane exactly.
@(private = "file")
frac_cracks :: proc(ctx: ^Frac_Context, d: ^Frac_Domain) {
	r := Frac_Random{d.seed ~ 0x51}
	u, v := frac_basis(d.axis)
	samples := frac_samples(ctx, d, 1500, &r)
	spread := make([]f64, len(samples), context.temp_allocator)
	flat := make([][2]f64, len(samples), context.temp_allocator)
	for p, i in samples {
		flat[i] = {hull_dot(p - d.impact, u), hull_dot(p - d.impact, v)}
		spread[i] = math.sqrt(flat[i].x * flat[i].x + flat[i].y * flat[i].y)
	}
	slice.sort(spread)
	reach := spread[len(spread) * 9 / 10]
	vary := f64(ctx.options.variation)
	scale := 1.0
	rays, rings := 0, 0
	angles: []f64
	radii: [][]f64
	seed := r
	for _ in 0 ..< 8 {
		n := f64(d.wanted) * scale
		rays = clamp(int(math.round(math.sqrt(n * 2.6))), 5, 48)
		rings = max(1, int(math.round(n / f64(rays))))
		r = seed
		turn := frac_next(&r) * math.TAU
		angles = make([]f64, rays, context.temp_allocator)
		radii = make([][]f64, rays, context.temp_allocator)
		for &a, i in angles {
			a = turn + (f64(i) + (frac_next(&r) - 0.5) * (0.2 + 0.5 * vary)) * math.TAU / f64(rays)
			radii[i] = make([]f64, rings, context.temp_allocator)
			for &x, k in radii[i] {
				step := (f64(k + 1) + (frac_next(&r) - 0.5) * (0.2 + 0.6 * vary)) / f64(rings)
				x = reach * math.pow(step, 1.5)
			}
		}
		// The cells that hold some of the pane.
		full := make([]bool, rays * rings, context.temp_allocator)
		count := 0
		for q in flat {
			w := -1
			for i in 0 ..< rays {
				a, b := frac_ray2(angles[i]), frac_ray2(angles[(i + 1) % rays])
				if a.x * q.y - a.y * q.x >= 0 && b.x * q.y - b.y * q.x < 0 && hull_dot({a.x + b.x, a.y + b.y, 0}, {q.x, q.y, 0}) > 0 {
					w = i
					break
				}
			}
			if w < 0 {
				continue
			}
			ring := 0
			for ring < rings - 1 {
				a := frac_ray2(angles[w]) * radii[w][ring]
				b := frac_ray2(angles[(w + 1) % rays]) * radii[(w + 1) % rays][ring]
				if frac_cross2(a, b, q) >= 0 {
					break
				}
				ring += 1
			}
			if !full[w * rings + ring] {
				full[w * rings + ring] = true
				count += 1
			}
		}
		if count == 0 || f64(count) >= 0.92 * f64(d.wanted) && f64(count) <= 1.1 * f64(d.wanted) {
			break
		}
		scale *= clamp(f64(d.wanted) / f64(count), 0.5, 2)
	}
	cells := make([][]Frac_Plane, rays * rings, context.temp_allocator)
	for w in 0 ..< rays {
		next := (w + 1) % rays
		da, db := frac_ray2(angles[w]), frac_ray2(angles[next])
		dir_a, dir_b := u * da.x + v * da.y, u * db.x + v * db.y
		na, nb := hull_cross(d.axis, dir_a), hull_cross(d.axis, dir_b)
		for ring in 0 ..< rings {
			planes := make([dynamic]Frac_Plane, context.temp_allocator)
			at := proc(d: ^Frac_Domain, rings, w, ring: int) -> i32 {
				return i32(d.first + w * rings + ring)
			}
			// The ray before it is another cell's ray after.
			append(&planes, Frac_Plane{-na, -hull_dot(na, d.impact), at(d, rings, (w + rays - 1) % rays, ring), false})
			append(&planes, Frac_Plane{nb, hull_dot(nb, d.impact), at(d, rings, next, ring), true})
			for side in 0 ..< 2 {
				k := ring - 1 + side
				if k < 0 || k >= rings - 1 {
					continue
				}
				p, q := d.impact + dir_a * radii[w][k], d.impact + dir_b * radii[next][k]
				n := hull_normalize(hull_cross(q - p, d.axis))
				o := hull_dot(n, p)
				if side == 0 {
					append(&planes, Frac_Plane{-n, -o, at(d, rings, w, ring - 1), false})
				} else {
					append(&planes, Frac_Plane{n, o, at(d, rings, w, ring + 1), true})
				}
			}
			cells[w * rings + ring] = planes[:]
		}
	}
	d.planes = cells
}

@(private = "file")
frac_ray2 :: #force_inline proc "contextless" (angle: f64) -> [2]f64 {
	return {math.cos(angle), math.sin(angle)}
}

// Clips a part to a cell of its domain. False when nothing is left of it.
@(private = "file")
frac_cell :: proc(ctx: ^Frac_Context, d: ^Frac_Domain, cell: int, solid: int, c: ^Frac_Chain, s: ^Frac_Scratch, order: []int, apart: []f64) -> bool {
	from := ctx.solids[solid].chain
	clear(&c.points)
	clear(&c.tris)
	snap := ctx.source.weld * 0.1
	if d.planes != nil {
		// Off the part altogether?
		for p in d.planes[cell] {
			lo, hi := ctx.solids[solid].lo, ctx.solids[solid].hi
			q := [3]f64{p.n.x > 0 ? lo.x : hi.x, p.n.y > 0 ? lo.y : hi.y, p.n.z > 0 ? lo.z : hi.z}
			if hull_dot(p.n, q) - p.d > 0 {
				return false
			}
		}
		append(&c.points, ..from.points[:])
		append(&c.tris, ..from.tris[:])
		for p in d.planes[cell] {
			frac_clip(c, s, p.n, p.d, snap, p.on_kept, p.key, i32(solid))
			if len(c.tris) == 0 {
				return false
			}
		}
		return true
	}
	append(&c.points, ..from.points[:])
	append(&c.tris, ..from.tris[:])
	site := d.sites[cell]
	radius :: proc(d: ^Frac_Domain, c: ^Frac_Chain, site: [3]f64) -> (r: f64) {
		for p in c.points {
			q := frac_metric(d, p - site)
			r = max(r, hull_dot(q, q))
		}
		return
	}
	reach := radius(d, c, site)
	for j in order {
		// No site further than twice the piece's reach can take of it.
		if apart[j] > 4 * reach {
			break
		}
		// The plane of a pair is the same numbers for both, turned round.
		a, b := d.sites[min(cell, j)], d.sites[max(cell, j)]
		n := frac_metric(d, frac_metric(d, b - a))
		length := hull_length(n)
		if length == 0 {
			continue
		}
		n /= length
		o := hull_dot(n, (a + b) / 2)
		count := len(c.points)
		if cell < j {
			frac_clip(c, s, n, o, snap, true, i32(d.first + j), i32(solid))
		} else {
			frac_clip(c, s, -n, -o, snap, false, i32(d.first + j), i32(solid))
		}
		if len(c.tris) == 0 {
			return false
		}
		if len(c.points) != count {
			reach = radius(d, c, site)
		}
	}
	return true
}

// The connected bits of a cell's chain, with their cuts told apart.
@(private = "file")
frac_bits :: proc(ctx: ^Frac_Context, c: ^Frac_Chain, domain, solid, cell: int, output: mem.Allocator) -> []Frac_Bit {
	frac_weld(c, ctx.source.weld)
	group, count := frac_groups(c.tris[:], len(c.points))
	if count == 0 {
		return nil
	}
	lists := make([][dynamic]Frac_Tri, count, context.temp_allocator)
	for &l in lists {
		l.allocator = context.temp_allocator
	}
	for t, i in c.tris {
		append(&lists[group[i]], t)
	}
	volume := make([]f64, count, context.temp_allocator)
	area := make([]f64, count, context.temp_allocator)
	bounds := make([][2][3]f64, count, context.temp_allocator)
	largest := 0
	for l, i in lists {
		volume[i] = frac_volume(c.points[:], l[:])
		lo, hi: [3]f64 = math.F64_MAX, -math.F64_MAX
		for t in l {
			area[i] += frac_area(c.points[:], t)
			for v in t.p {
				p := c.points[v]
				lo = {min(lo.x, p.x), min(lo.y, p.y), min(lo.z, p.z)}
				hi = {max(hi.x, p.x), max(hi.y, p.y), max(hi.z, p.z)}
			}
		}
		bounds[i] = {lo, hi}
		if volume[i] > volume[largest] {
			largest = i
		}
	}
	// A hollow no cut reached, and slivers of no volume, stay with the bit
	// around them.
	none := 1e-3 * ctx.source.weld * ctx.source.diagonal * ctx.source.diagonal
	onto := make([]int, count, context.temp_allocator)
	for &to, i in onto {
		to = i
		if volume[i] > none {
			continue
		}
		to = largest
		for k in 0 ..< count {
			if volume[k] <= none || volume[k] >= volume[to] {
				continue
			}
			a, b := bounds[i], bounds[k]
			if a[0].x >= b[0].x && a[0].y >= b[0].y && a[0].z >= b[0].z && a[1].x <= b[1].x && a[1].y <= b[1].y && a[1].z <= b[1].z {
				to = k
			}
		}
	}
	context.allocator = output
	out := make([dynamic]Frac_Bit)
	for i in 0 ..< count {
		if onto[i] != i {
			continue
		}
		if volume[i] <= none && area[i] < ctx.source.weld * ctx.source.diagonal {
			continue
		}
		merged := make([dynamic]Frac_Tri, context.temp_allocator)
		for k in 0 ..< count {
			if onto[k] == i {
				append(&merged, ..lists[k][:])
			}
		}
		made := frac_solid_of(c.points[:], merged[:])
		bit := Frac_Bit {
			domain = domain,
			solid  = solid,
			cell   = cell,
			chain  = made.chain,
			volume = frac_volume(made.chain.points[:], made.chain.tris[:]),
		}
		bit.lo, bit.hi = frac_bounds(made.chain.points[:])
		frac_regions(&bit)
		append(&out, bit)
	}
	return out[:]
}

@(private = "file")
frac_regions :: proc(bit: ^Frac_Bit) {
	tris := bit.chain.tris[:]
	parent := make([]i32, len(tris), context.temp_allocator)
	for &p, i in parent {
		p = i32(i)
	}
	edges := frac_edges(tris)
	for i := 0; i < len(edges); {
		k := i
		for ; k < len(edges) && edges[k].key == edges[i].key; k += 1 {}
		for a in i ..< k {
			for b in a + 1 ..< k {
				x, y := tris[edges[a].tri], tris[edges[b].tri]
				if x.kind == .Cut && y.kind == .Cut && x.key == y.key {
					frac_join(parent, edges[a].tri, edges[b].tri)
				}
			}
		}
		i = k
	}
	bit.region = make([]i32, len(tris))
	number := make([]i32, len(tris), context.temp_allocator)
	regions := make([dynamic]Frac_Region)
	for t, i in tris {
		bit.region[i] = -1
		if t.kind != .Cut {
			continue
		}
		root := frac_find(parent, i32(i))
		if number[root] == 0 {
			append(&regions, Frac_Region{key = t.key})
			number[root] = i32(len(regions))
		}
		r := &regions[number[root] - 1]
		bit.region[i] = number[root] - 1
		a := frac_area(bit.chain.points[:], t)
		r.area += a
		r.centre += (bit.chain.points[t.p[0]] + bit.chain.points[t.p[1]] + bit.chain.points[t.p[2]]) / 3 * a
	}
	for &r in regions {
		r.centre /= max(r.area, 1e-300)
	}
	bit.regions = regions[:]
}

// ---- pieces ---------------------------------------------------------------------------------

// Two bits that meet in a cut: the regions that lie on each other, or -1
// when only their cells do.
@(private)
Frac_Pair :: struct {
	bits:    [2]int,
	regions: [2]int,
	area:    f64,
}

// Cuts the domains into about total pieces. again: a domain that comes out
// short of its count is cut once more into more cells.
@(private)
frac_break :: proc(ctx: ^Frac_Context, domains: []Frac_Domain, total: int, again: bool) -> []Fracture_Piece {
	Work :: struct {
		ctx:     ^Frac_Context,
		domains: []Frac_Domain,
		cells:   [][2]int,
		bits:    [][]Frac_Bit,
		output:  mem.Allocator,
	}
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil {
		return nil
	}
	defer virtual.arena_destroy(&arena)
	shared: mem.Mutex_Allocator
	mem.mutex_allocator_init(&shared, virtual.arena_allocator(&arena))
	context.temp_allocator = virtual.arena_allocator(&arena)

	bits: [dynamic]Frac_Bit
	groups: []int
	pairs: []Frac_Pair
	pieces := 0
	for try in 0 ..< 3 {
		cells := make([dynamic][2]int, context.temp_allocator)
		for &d, i in domains {
			d.first = len(cells)
			n := 1
			d.sites, d.planes = nil, nil
			if d.wanted <= 1 || d.style == .Parts {
				d.sites = make([][3]f64, 1, context.temp_allocator)
			} else if d.pane {
				frac_cracks(ctx, &d)
				n = len(d.planes)
			} else {
				frac_sites(ctx, &d)
				n = len(d.sites)
			}
			for k in 0 ..< n {
				append(&cells, [2]int{i, k})
			}
		}
		work := Work{ctx, domains, cells[:], make([][]Frac_Bit, len(cells), context.temp_allocator), mem.mutex_allocator(&shared)}
		parallel_for(len(cells), parallel_workers(len(cells), ctx.threads, 1), &work, proc(data: rawptr, worker, item: int) {
			w := (^Work)(data)
			arena: virtual.Arena
			if virtual.arena_init_growing(&arena) != nil {
				return
			}
			defer virtual.arena_destroy(&arena)
			context.allocator = virtual.arena_allocator(&arena)
			context.temp_allocator = context.allocator
			d := &w.domains[w.cells[item][0]]
			cell := w.cells[item][1]
			order: []int
			apart: []f64
			if d.planes == nil {
				apart = make([]f64, len(d.sites))
				order = make([]int, len(d.sites) - 1)
				at := 0
				for s, i in d.sites {
					q := frac_metric(d, s - d.sites[cell])
					apart[i] = hull_dot(q, q)
					if i != cell {
						order[at] = i
						at += 1
					}
				}
				context.user_ptr = raw_data(apart)
				slice.sort_by(order, proc(a, b: int) -> bool {
					apart := ([^]f64)(context.user_ptr)
					return apart[a] < apart[b] || apart[a] == apart[b] && a < b
				})
			}
			s: Frac_Scratch
			chain: Frac_Chain
			out := make([dynamic]Frac_Bit)
			for solid in d.solids {
				if frac_cell(w.ctx, d, cell, solid, &chain, &s, order, apart) {
					append(&out, ..frac_bits(w.ctx, &chain, w.cells[item][0], solid, d.first + cell, w.output))
				}
			}
			w.bits[item] = slice.clone(out[:], w.output)
		})
		bits = make([dynamic]Frac_Bit, context.temp_allocator)
		for list in work.bits {
			append(&bits, ..list)
		}
		groups, pairs, pieces = frac_group(ctx, domains, bits[:], total)
		// Cells that missed the part, or bits joined for being small, leave
		// too few: more cells.
		if !again || pieces * 20 >= total * 17 || try == 2 {
			break
		}
		for &d in domains {
			if d.wanted > 1 {
				d.wanted = min(int(math.ceil(f64(d.wanted) * clamp(f64(total) / f64(max(pieces, 1)), 1.15, 3))), 4 * FRACTURE_MOST_PIECES)
			}
		}
	}

	// The largest piece first.
	Group :: struct {
		volume: f64,
		root:   int,
	}
	order := make([dynamic]Group, context.temp_allocator)
	volumes := make([]f64, len(bits), context.temp_allocator)
	for b, i in bits {
		volumes[groups[i]] += b.volume
	}
	for g, i in groups {
		if g == i {
			append(&order, Group{volumes[i], i})
		}
	}
	slice.sort_by(order[:], proc(a, b: Group) -> bool {
		return a.volume > b.volume || a.volume == b.volume && a.root < b.root
	})
	Finish :: struct {
		ctx:     ^Frac_Context,
		domains: []Frac_Domain,
		bits:    []Frac_Bit,
		groups:  []int,
		pairs:   []Frac_Pair,
		order:   []Group,
		grain:   f64,
		out:     []Fracture_Piece,
		chains:  []Frac_Chain,
		keep:    mem.Allocator,
	}
	volume: f64
	for g in order {
		volume += g.volume
	}
	keep: mem.Mutex_Allocator
	f := Finish {
		ctx     = ctx,
		domains = domains,
		bits    = bits[:],
		groups  = groups,
		pairs   = pairs,
		order   = order[:],
		grain   = math.pow(max(volume, 1e-12) / f64(max(len(order), 1)), 1.0 / 3.0),
		out     = make([]Fracture_Piece, len(order), ctx.output),
	}
	// Only the first break's surfaces are kept, for the second.
	if ctx.chains == nil && ctx.options.second_count > 1 && virtual.arena_init_growing(&ctx.arena) == nil {
		mem.mutex_allocator_init(&keep, virtual.arena_allocator(&ctx.arena))
		f.keep = mem.mutex_allocator(&keep)
		f.chains = make([]Frac_Chain, len(order), f.keep)
		ctx.chains = f.chains
	}
	parallel_for(len(order), parallel_workers(len(order), ctx.threads, 1), &f, proc(data: rawptr, worker, item: int) {
		f := (^Finish)(data)
		arena: virtual.Arena
		if virtual.arena_init_growing(&arena) != nil {
			return
		}
		defer virtual.arena_destroy(&arena)
		context.allocator = virtual.arena_allocator(&arena)
		context.temp_allocator = context.allocator
		mine := make([dynamic]int)
		for g, i in f.groups {
			if g == f.order[item].root {
				append(&mine, i)
			}
		}
		d := f.domains[f.bits[f.order[item].root].domain]
		chain := frac_join_bits(f.ctx, f.bits, mine[:], f.pairs)
		frac_roughen(f.ctx, &chain, d, f.grain)
		f.out[item] = frac_piece(f.ctx, chain, d, f.ctx.output)
		if f.chains != nil {
			f.chains[item] = {slice.clone_to_dynamic(chain.points[:], f.keep), slice.clone_to_dynamic(chain.tris[:], f.keep)}
		}
	})
	return f.out
}

// Which bits make a piece together: each bit's group, by the group's first
// bit. Bits of touching parts in one cell are one; then the smallest piece
// goes to the neighbour it shares the most cut with, until none is under the
// smallest size and there are no more than total.
@(private = "file")
frac_group :: proc(ctx: ^Frac_Context, domains: []Frac_Domain, bits: []Frac_Bit, total: int) -> (groups: []int, pairs: []Frac_Pair, count: int) {
	Side :: struct {
		low, high:   i32,
		solid:       int,
		bit, region: int,
	}
	sides := make([dynamic]Side, context.temp_allocator)
	for b, i in bits {
		for r, k in b.regions {
			append(&sides, Side{min(i32(b.cell), r.key), max(i32(b.cell), r.key), b.solid, i, k})
		}
	}
	slice.sort_by(sides[:], proc(a, b: Side) -> bool {
		switch {
		case a.low != b.low:
			return a.low < b.low
		case a.high != b.high:
			return a.high < b.high
		case a.solid != b.solid:
			return a.solid < b.solid
		case a.bit != b.bit:
			return a.bit < b.bit
		}
		return a.region < b.region
	})
	touching :: proc(a_lo, a_hi, b_lo, b_hi: [3]f64, slack: f64) -> bool {
		return a_lo.x <= b_hi.x + slack && b_lo.x <= a_hi.x + slack && a_lo.y <= b_hi.y + slack && b_lo.y <= a_hi.y + slack && a_lo.z <= b_hi.z + slack && b_lo.z <= a_hi.z + slack
	}
	made := make([dynamic]Frac_Pair, context.temp_allocator)
	slack := 0.002 * ctx.source.diagonal
	for i := 0; i < len(sides); {
		k := i
		for k < len(sides) && sides[k].low == sides[i].low && sides[k].high == sides[i].high && sides[k].solid == sides[i].solid {
			k += 1
		}
		for a in i ..< k {
			x := bits[sides[a].bit]
			if i32(x.cell) != sides[a].low {
				continue
			}
			r := x.regions[sides[a].region]
			match := -1
			for b in i ..< k {
				y := bits[sides[b].bit]
				if i32(y.cell) != sides[b].high {
					continue
				}
				q := y.regions[sides[b].region]
				if hull_length(q.centre - r.centre) < 20 * ctx.source.weld && abs(q.area - r.area) < 0.001 * r.area + ctx.source.weld * ctx.source.diagonal * 0.01 {
					match = b
					break
				}
			}
			if match >= 0 {
				append(&made, Frac_Pair{{sides[a].bit, sides[match].bit}, {sides[a].region, sides[match].region}, r.area})
				continue
			}
			for b in i ..< k {
				y := bits[sides[b].bit]
				if i32(y.cell) == sides[b].high && touching(x.lo, x.hi, y.lo, y.hi, slack) {
					append(&made, Frac_Pair{{sides[a].bit, sides[b].bit}, {-1, -1}, min(r.area, y.regions[sides[b].region].area) * 0.1})
				}
			}
		}
		i = k
	}
	pairs = made[:]

	Group :: struct {
		volume: f64,
		lo, hi: [3]f64,
	}
	parent := make([]i32, len(bits), context.temp_allocator)
	state := make([]Group, len(bits), context.temp_allocator)
	whole: f64
	for b, i in bits {
		parent[i] = i32(i)
		state[i] = {b.volume, b.lo, b.hi}
		whole += b.volume
	}
	join_ :: proc(parent: []i32, state: []Group, a, b: int) -> int {
		x, y := min(a, b), max(a, b)
		parent[y] = i32(x)
		p, q := state[x], state[y]
		state[x] = {
			p.volume + q.volume,
			{min(p.lo.x, q.lo.x), min(p.lo.y, q.lo.y), min(p.lo.z, q.lo.z)},
			{max(p.hi.x, q.hi.x), max(p.hi.y, q.hi.y), max(p.hi.z, q.hi.z)},
		}
		return x
	}
	count = len(bits)
	for a in 0 ..< len(bits) {
		for b in a + 1 ..< len(bits) {
			if bits[a].cell != bits[b].cell {
				break
			}
			if bits[a].solid != bits[b].solid && touching(bits[a].lo, bits[a].hi, bits[b].lo, bits[b].hi, slack) {
				x, y := int(frac_find(parent, i32(a))), int(frac_find(parent, i32(b)))
				if x != y {
					join_(parent, state, x, y)
					count -= 1
				}
			}
		}
	}
	weight := make([]f64, len(bits), context.temp_allocator)
	// The last piece of a section stays, however small: what was sliced apart
	// is not put together again.
	alone := make([]bool, len(bits), context.temp_allocator)
	section_of :: #force_inline proc(domains: []Frac_Domain, bits: []Frac_Bit, bit: int) -> int {
		return domains[bits[bit].domain].section
	}
	for count > 1 {
		tiny := 0.01 * whole / f64(max(total, 1))
		pick, small, least := -1, false, math.F64_MAX
		for g, i in state {
			if parent[i] != i32(i) || alone[i] {
				continue
			}
			d := g.hi - g.lo
			under := max(d.x, d.y, d.z) < ctx.smallest || g.volume < tiny
			if under && !small || (under == small) && g.volume < least {
				pick, small, least = i, under, g.volume
			}
		}
		if pick < 0 || !small && count <= total {
			break
		}
		slice.zero(weight)
		for p in pairs {
			a, b := int(frac_find(parent, i32(p.bits[0]))), int(frac_find(parent, i32(p.bits[1])))
			if a == pick && b != pick {
				weight[b] += p.area
			} else if b == pick && a != pick {
				weight[a] += p.area
			}
		}
		to := -1
		for w, i in weight {
			if w > 0 && (to < 0 || w > weight[to]) {
				to = i
			}
		}
		if to < 0 {
			// A part on its own (a bolt): the nearest piece, the larger of
			// several it touches.
			near := math.F64_MAX
			p := state[pick]
			for g, i in state {
				if parent[i] != i32(i) || i == pick || section_of(domains, bits, i) != section_of(domains, bits, pick) {
					continue
				}
				gap := [3]f64{max(g.lo.x - p.hi.x, p.lo.x - g.hi.x, 0), max(g.lo.y - p.hi.y, p.lo.y - g.hi.y, 0), max(g.lo.z - p.hi.z, p.lo.z - g.hi.z, 0)}
				length := hull_length(gap)
				if length < near - slack || length < near + slack && (to < 0 || g.volume > state[to].volume) {
					near, to = min(near, length), i
				}
			}
		}
		if to < 0 {
			alone[pick] = true
			continue
		}
		join_(parent, state, pick, to)
		count -= 1
	}
	groups = make([]int, len(bits), context.temp_allocator)
	for &g, i in groups {
		g = int(frac_find(parent, i32(i)))
	}
	return
}
