package presenters

import "core:fmt"
import "core:math"
import "core:math/linalg"

import "../domain"
import "../jsondoc"

// What weighing a clip found, in a line.
anim_weight_text :: proc(report: domain.Anim_Weigh_Report, allocator := context.temp_allocator) -> string {
	if report.skipped != "" {
		return fmt.aprintf("not weighed: %s", report.skipped, allocator = allocator)
	}
	air := 0
	for a in report.air {
		air += int(a)
	}
	return fmt.aprintf("lacks %.0f%% of its weight in the middle, %.0f%% at most in 19 of 20 frames; %d of %d frames in the air", report.lack_median * 100, report.lack_p95 * 100, air, len(report.air), allocator = allocator)
}

// Why a clip that is out of balance stays as it was drawn.
balance_kept_text :: proc(kept: domain.Balance_Kept) -> string {
	switch kept {
	case .None:
	case .No_Better:
		return "no movement near the drawn one carries it much better"
	case .Worse:
		return "it would get a fault it has not now"
	case .Joins:
		return "it would no longer join the clips it joins"
	}
	return ""
}

anim_weight_json :: proc(body: domain.Anim_Body, report: domain.Anim_Weigh_Report, fps: f32) -> jsondoc.Object {
	number :: proc(v: f32) -> jsondoc.Value {
		return jsondoc.Number(fmt.tprintf("%.3f", v))
	}
	doc: jsondoc.Object
	if report.skipped != "" {
		jsondoc.set(&doc, "skipped", report.skipped)
		return doc
	}
	jsondoc.set(&doc, "weight_kg", number(report.kilos))
	jsondoc.set(&doc, "lack_median", number(report.lack_median))
	jsondoc.set(&doc, "lack_p95", number(report.lack_p95))
	jsondoc.set(&doc, "frames_short", jsondoc.Number(fmt.tprint(report.frames_short)))
	least := max(f32)
	for v, f in report.inside {
		if !report.air[f] {
			least = min(least, v)
		}
	}
	jsondoc.set(&doc, "pressed_point_inside_mm", number(domain.anim_mm(body, least)))
	flights: jsondoc.Array
	for f in report.flights {
		about: jsondoc.Object
		jsondoc.set(&about, "from_s", number(f32(f.first) / fps))
		jsondoc.set(&about, "to_s", number(f32(f.last) / fps))
		jsondoc.set(&about, "fall_off_mps2", number(f.off))
		jsondoc.set(&about, "spin_off_mps2", number(f.spin))
		append(&flights, about)
	}
	jsondoc.set(&doc, "flights", flights)
	list: jsondoc.Array
	for f in report.findings {
		append(&list, anim_finding_json(f, fps))
	}
	jsondoc.set(&doc, "findings", list)
	return doc
}

// ---- the picture

@(private = "file")
Color :: [3]u8
@(private = "file")
PAPER :: Color{24, 28, 32}
@(private = "file")
INK :: Color{215, 215, 215}
@(private = "file")
FAINT :: Color{95, 100, 105}
@(private = "file")
HELD :: Color{230, 200, 90}
@(private = "file")
FLYING :: Color{90, 200, 255}
@(private = "file")
STANDS :: Color{120, 220, 120}
@(private = "file")
DRAWN :: Color{150, 120, 190}
@(private = "file")
SHORT :: Color{240, 90, 70}

// The path of the centre of mass from the side and from above with what
// stands, and under them what the ground cannot give, over the time. drawn is
// the clip before it was mended, nil when it was only weighed.
anim_weight_picture :: proc(body: domain.Anim_Body, take: domain.Anim_Take, report: domain.Anim_Weigh_Report, drawn: ^domain.Anim_Weigh_Report, allocator := context.allocator) -> domain.Image {
	WIDE :: 1400
	HIGH :: 900
	PLOT :: 560
	img := domain.Image{width = WIDE, height = HIGH, pixels = make([]u8, WIDE * HIGH * 4, allocator)}
	for i in 0 ..< WIDE * HIGH {
		img.pixels[i * 4], img.pixels[i * 4 + 1], img.pixels[i * 4 + 2], img.pixels[i * 4 + 3] = PAPER.r, PAPER.g, PAPER.b, 255
	}
	write(&img, 20, 16, fmt.tprintf("%s: YELLOW HELD, BLUE IN THE AIR, GREEN WHAT STANDS%s", take.clip.name, drawn != nil ? ", VIOLET AS DRAWN" : ""), INK)
	ahead, left := domain.anim_ground_axes(body)
	up := body.profile.up
	for view in 0 ..< 2 {
		// Ahead is to the right in both.
		axes := [2][3]f32{ahead, view == 0 ? up : left}
		low, high := [2]f32{max(f32), max(f32)}, [2]f32{min(f32), min(f32)}
		flat :: proc(p: [3]f32, axes: [2][3]f32) -> [2]f32 {
			return {linalg.dot(p, axes[0]), linalg.dot(p, axes[1])}
		}
		take_in :: proc(p: [2]f32, low, high: ^[2]f32) {
			low^, high^ = linalg.min(low^, p), linalg.max(high^, p)
		}
		for c, f in report.centre {
			take_in(flat(c, axes), &low, &high)
			if drawn != nil {
				take_in(flat(drawn.centre[f], axes), &low, &high)
			}
			for t in report.support[f] {
				take_in(flat(t.at, axes), &low, &high)
			}
		}
		if view == 0 {
			low.y = min(low.y, take.ground)
		}
		middle := (low + high) * .5
		scale := min(620 / max(high.x - low.x, .2 * body.size), (PLOT - 120) / max(high.y - low.y, .2 * body.size))
		at := [2]f32{view == 0 ? 350 : 1050, 60 + PLOT / 2}
		put :: proc(p, middle, at: [2]f32, scale: f32) -> [2]f32 {
			return {at.x + (p.x - middle.x) * scale, at.y - (p.y - middle.y) * scale}
		}
		write(&img, int(at.x) - 330, 50, view == 0 ? "FROM THE SIDE" : "FROM ABOVE", INK)
		// A tenth of a metre, to measure by.
		tenth := .1 / body.meters * scale
		line(&img, {at.x - 330, 84}, {at.x - 330 + tenth, 84}, FAINT, 2)
		write(&img, int(at.x - 320 + tenth), 79, "0.1 M", FAINT)
		if view == 0 {
			y := put({0, take.ground}, middle, at, scale).y
			line(&img, {at.x - 330, y}, {at.x + 330, y}, FAINT, 2)
		}
		for touches in report.support {
			for t in touches {
				disc(&img, put(flat(t.at, axes), middle, at, scale), 3, STANDS)
			}
		}
		if drawn != nil {
			for f in 1 ..< len(drawn.centre) {
				line(&img, put(flat(drawn.centre[f - 1], axes), middle, at, scale), put(flat(drawn.centre[f], axes), middle, at, scale), DRAWN, 2)
			}
		}
		last := len(report.centre) - 1
		for f in 1 ..= last {
			line(&img, put(flat(report.centre[f - 1], axes), middle, at, scale), put(flat(report.centre[f], axes), middle, at, scale), report.air[f] ? FLYING : HELD, 3)
		}
		for k in 0 ..= 4 {
			f := last * k / 4
			p := put(flat(report.centre[f], axes), middle, at, scale)
			disc(&img, p, 5, INK)
			write(&img, int(p.x) + 8, int(p.y) - 18, fmt.tprintf("%.2f", f32(f) / take.clip.fps), INK)
		}
	}

	// The lack, 0 to 1 body weights.
	BASE :: f32(HIGH - 40)
	TALL :: f32(170)
	LEFT :: f32(70)
	limit := domain.anim_limits(body.contract.limits).balance
	write(&img, 20, int(BASE - TALL) - 34, "WEIGHT THE GROUND CANNOT GIVE", INK)
	width := (f32(WIDE) - LEFT - 20) / f32(len(report.lack))
	for lack, f in report.lack {
		x := LEFT + (f32(f) + .5) * width
		if report.air[f] {
			line(&img, {x, BASE + 4}, {x, BASE + 10}, FLYING, max(width, 1))
			continue
		}
		line(&img, {x, BASE}, {x, BASE - min(lack, 1) * TALL}, lack > limit ? SHORT : STANDS, max(width - 1, 1))
	}
	if drawn != nil {
		for f in 1 ..< len(drawn.lack) {
			x := LEFT + (f32(f) + .5) * width
			line(&img, {x - width, BASE - min(drawn.lack[f - 1], 1) * TALL}, {x, BASE - min(drawn.lack[f], 1) * TALL}, DRAWN, 2)
		}
	}
	line(&img, {LEFT, BASE - limit * TALL}, {WIDE - 20, BASE - limit * TALL}, INK, 1)
	write(&img, 10, int(BASE - limit * TALL) - 5, fmt.tprintf("%.0f%%", limit * 100), INK)
	line(&img, {LEFT, BASE}, {WIDE - 20, BASE}, FAINT, 1)
	for k in 0 ..= 8 {
		at := f32(len(report.lack) - 1) * f32(k) / 8
		write(&img, int(LEFT + (at + .5) * width) - 16, int(BASE) + 16, fmt.tprintf("%.2f", at / take.clip.fps), FAINT)
	}
	return img
}

@(private = "file")
dot :: proc(img: ^domain.Image, x, y: int, color: Color) {
	if x < 0 || y < 0 || x >= img.width || y >= img.height {
		return
	}
	copy(img.pixels[(y * img.width + x) * 4:][:3], []u8{color.r, color.g, color.b})
}

@(private = "file")
disc :: proc(img: ^domain.Image, at: [2]f32, radius: f32, color: Color) {
	r := int(math.ceil(radius))
	for y in -r ..= r {
		for x in -r ..= r {
			if f32(x * x + y * y) <= radius * radius {
				dot(img, int(at.x) + x, int(at.y) + y, color)
			}
		}
	}
}

@(private = "file")
line :: proc(img: ^domain.Image, a, b: [2]f32, color: Color, thick: f32) {
	along := b - a
	steps := max(int(max(abs(along.x), abs(along.y))), 1)
	// Thick across the way it runs.
	flat := abs(along.x) > abs(along.y)
	for i in 0 ..= steps {
		p := a + along * (f32(i) / f32(steps))
		for w in 0 ..< max(int(thick), 1) {
			off := w - int(thick) / 2
			dot(img, int(p.x) + (flat ? 0 : off), int(p.y) + (flat ? off : 0), color)
		}
	}
}

// Letters three dots wide and five high, a row in three bits from the top
// down: enough to label a picture without a font file.
@(private = "file")
GLYPHS := #partial [128]u16 {
	'0' = 0o75557, '1' = 0o26227, '2' = 0o71747, '3' = 0o71717, '4' = 0o55711,
	'5' = 0o74717, '6' = 0o74757, '7' = 0o71122, '8' = 0o75757, '9' = 0o75717,
	'A' = 0o25755, 'B' = 0o65656, 'C' = 0o34443, 'D' = 0o65556, 'E' = 0o74647,
	'F' = 0o74644, 'G' = 0o34553, 'H' = 0o55755, 'I' = 0o72227, 'J' = 0o11152,
	'K' = 0o55655, 'L' = 0o44447, 'M' = 0o57755, 'N' = 0o65555, 'O' = 0o25552,
	'P' = 0o65644, 'Q' = 0o25573, 'R' = 0o65655, 'S' = 0o34216, 'T' = 0o72222,
	'U' = 0o55557, 'V' = 0o55552, 'W' = 0o55775, 'X' = 0o55255, 'Y' = 0o55222,
	'Z' = 0o71247, '.' = 0o00002, ',' = 0o00024, ':' = 0o02020, '-' = 0o00700,
	'_' = 0o00007, '%' = 0o51245, '|' = 0o22222, '(' = 0o24442, ')' = 0o21112,
	'+' = 0o02720, '/' = 0o11244,
}

@(private = "file")
write :: proc(img: ^domain.Image, x, y: int, text: string, color: Color) {
	SIZE :: 2
	x := x
	for letter in text {
		letter := letter >= 'a' && letter <= 'z' ? letter - 'a' + 'A' : letter
		bits := letter < 128 ? GLYPHS[letter] : 0
		for i in 0 ..< 15 {
			if bits >> uint(14 - i) & 1 == 0 {
				continue
			}
			for k in 0 ..< SIZE * SIZE {
				dot(img, x + i % 3 * SIZE + k % SIZE, y + i / 3 * SIZE + k / SIZE, color)
			}
		}
		x += 4 * SIZE
	}
}
