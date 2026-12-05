package main

import "core:fmt"
import "core:strconv"
import "core:strings"

import sdl "vendor:sdl3"

import "../domain/importer"
import "../formats/model"
import "../presenters"
import clay "../vendor/clay"

// The asset browser every importer window shares (Unity, Unreal, Godot): a
// source's catalog with lazy thumbnails, name, type, triangles and size, its
// folders, kind filters, search, sorting by column and a multi-selection, and
// the asset under the cursor in the side panel. A window keeps one in its
// state, opens its source and makes thumbnails and imports on its own jobs;
// the browser draws the rows and says which thumbnails the rows in view want.

Browser :: struct {
	// Its elements' ids start with it ("unity", "unreal", "godot").
	name:        string,
	// The filter, the rows it shows, the row under the cursor, the assets
	// chosen (by catalog index) and the anchor of a Shift range.
	search:      Field,
	kinds:       bit_set[importer.Asset_Kind],
	folder:      string,
	sort:        importer.Sort_Key,
	descending:  bool,
	shown:       [dynamic]int,
	shown_of:    string,
	cursor:      int,
	anchor:      int,
	chosen:      [dynamic]bool,
	// Per asset: its thumbnail's texture, and 0 not asked, 1 asked, 2 done.
	textures:    [dynamic]^sdl.Texture,
	thumb_state: [dynamic]u8,
	// Rows in view this frame without a thumbnail yet.
	wanted:      [dynamic]int,
}

// A thumbnail's custom element: the browser and the asset's catalog index.
Browser_Draw :: struct {
	browser: ^Browser,
	asset:   int,
}

// A row of the side panel after Name, Type, Triangles and Size.
Browser_Value :: struct {
	key, value: string,
	// A path: cut at its start, so its end shows.
	from_start: bool,
}

BROWSER_THUMB :: 40
// Thumbnails are made this large (Unreal saves them at 256) so the side
// panel's preview (288 wide) is drawn from them without blocks.
BROWSER_THUMB_PIXELS :: 256
// Thumbnails one job makes: a screenful of rows.
BROWSER_THUMBS_PER_JOB :: 32
// From this window width (logical) the folders show beside the list and the
// side panel takes its wide width.
@(private = "file")
BROWSER_ROOMY :: 1180
@(private = "file")
BROWSER_FOLDERS_WIDTH :: 220

@(private = "file")
browser_id :: proc(b: ^Browser, part: string) -> string {
	return fmt.tprintf("%s-%s", b.name, part)
}

// A source opened: nothing chosen, no thumbnails, every folder.
browser_open :: proc(b: ^Browser, count: int) {
	browser_textures_free(b)
	resize(&b.chosen, count)
	for &c in b.chosen {
		c = false
	}
	resize(&b.textures, count)
	resize(&b.thumb_state, count)
	delete(b.folder)
	b.folder, b.cursor, b.anchor = "", -1, -1
	delete(b.shown_of)
	b.shown_of = ""
}

browser_textures_free :: proc(b: ^Browser) {
	for t in b.textures {
		if t != nil {
			sdl.DestroyTexture(t)
		}
	}
	clear(&b.textures)
	clear(&b.thumb_state)
}

// Thumbnails a job made into textures; one not made (cancelled) is asked
// for again.
browser_thumbs_made :: proc(b: ^Browser, indices: []int, thumbs: []model.Image, ready: []bool) {
	for index, k in indices {
		if !ready[k] {
			b.thumb_state[index] = 0
			continue
		}
		b.thumb_state[index] = 2
		img := thumbs[k]
		if img.width == 0 {
			continue
		}
		texture := sdl.CreateTexture(ui.renderer, .RGBA32, .STATIC, i32(img.width), i32(img.height))
		if texture != nil {
			_ = sdl.SetTextureScaleMode(texture, .LINEAR)
			_ = sdl.SetTextureBlendMode(texture, sdl.BLENDMODE_BLEND)
			_ = sdl.UpdateTexture(texture, nil, raw_data(img.pixels), i32(img.width * 4))
			b.textures[index] = texture
		}
	}
}

// The thumbnails to make next (temp), at most a job's worth of the rows in
// view, each asked for once; called once a frame, while no job makes any.
browser_thumbs_wanted :: proc(b: ^Browser) -> []int {
	asked := make([dynamic]int, 0, BROWSER_THUMBS_PER_JOB, context.temp_allocator)
	for index in b.wanted {
		if len(asked) < BROWSER_THUMBS_PER_JOB && b.thumb_state[index] == 0 {
			b.thumb_state[index] = 1
			append(&asked, index)
		}
	}
	clear(&b.wanted)
	return asked[:]
}

// The filter the controls make.
browser_filter :: proc(b: ^Browser) -> importer.Filter {
	return {kinds = b.kinds, search = strings.trim_space(field_text(&b.search)), folder = b.folder, sort = b.sort, descending = b.descending}
}

// The rows shown, made again when the filter changes; the row under the
// cursor stays on its asset while it is still shown. Sorted by triangles,
// every shown model not measured yet asks for its thumbnail (a window whose
// thumbnails measure models fills them in).
browser_shown :: proc(b: ^Browser, catalog: ^importer.Catalog) -> []int {
	f := browser_filter(b)
	key := fmt.tprintf("%v|%s|%s|%v|%v|%p", f.kinds, f.search, f.folder, f.sort, f.descending, catalog)
	if key != b.shown_of {
		at := b.cursor >= 0 && b.cursor < len(b.shown) ? b.shown[b.cursor] : -1
		delete(b.shown_of)
		b.shown_of = strings.clone(key, ui.ctx.allocator)
		clear(&b.shown)
		append(&b.shown, ..importer.filter_assets(catalog, f, context.temp_allocator))
		b.cursor = min(b.cursor, len(b.shown) - 1)
		for i, r in b.shown {
			if i == at {
				b.cursor = r
				break
			}
		}
	}
	if f.sort == .Triangles {
		for i in b.shown {
			if catalog.assets[i].kind == .Model && catalog.assets[i].triangles < 0 && b.thumb_state[i] == 0 {
				append(&b.wanted, i)
			}
		}
	}
	return b.shown[:]
}

// Shows the rows again (triangles measured move rows when sorted by them).
browser_reshow :: proc(b: ^Browser) {
	delete(b.shown_of)
	b.shown_of = ""
}

// The ids chosen, in the catalog's order; all_shown when they are exactly
// the importable rows the filter shows.
browser_chosen :: proc(b: ^Browser, catalog: ^importer.Catalog) -> (ids: []string, all_shown: bool) {
	out := make([dynamic]string, context.temp_allocator)
	for c, i in b.chosen {
		if c {
			append(&out, catalog.assets[i].id)
		}
	}
	all_shown = len(out) > 0
	importable := 0
	for i in b.shown {
		if catalog.assets[i].kind in importer.IMPORTABLE_KINDS {
			importable += 1
			all_shown &&= b.chosen[i]
		}
	}
	all_shown &&= importable == len(out)
	return out[:], all_shown
}

browser_select_shown :: proc(b: ^Browser, catalog: ^importer.Catalog, on: bool) {
	for i in b.shown {
		if catalog.assets[i].kind in importer.IMPORTABLE_KINDS {
			b.chosen[i] = on
		}
	}
}

// ---- layout -----------------------------------------------------------------------------------

browser_folders_shown :: proc(opened: bool) -> bool {
	return ui.width / ui.scale >= BROWSER_ROOMY && opened
}

browser_side_width :: proc() -> f32 {
	return ui.width / ui.scale >= BROWSER_ROOMY ? 320 : 240
}

// The width the browser's content has (logical): the window less the
// folders, the side panel, their borders and the browser's padding. Every
// row in it is laid out to fit, so nothing pushes the side panel off.
browser_room :: proc(opened: bool) -> f32 {
	w := ui.width / ui.scale - browser_side_width() - 1 - 2 * SPACE_4
	if browser_folders_shown(opened) {
		w -= BROWSER_FOLDERS_WIDTH + 1
	}
	return max(w, 0)
}

// A button's width (device pixels) for its text.
browser_button_width :: proc(text: string) -> f32 {
	return text_width(text, .Regular, pxu(SIZE_BODY)) + 2 * px(SPACE_3) + 2
}

// Text on one line in width (logical pixels), cut with an ellipsis when it
// does not fit and then whole in a tooltip while hovered (rule LN9).
browser_cut :: proc(id: string, index: u32, text: string, size: f32, width: f32, color: clay.Color, font := Font.Regular, from_start := false) {
	eid := clay.ID(id, index)
	shown := elide(text, font, pxu(size), px(width), from_start)
	if clay.UI(eid)({layout = {sizing = {fixed(width), fit()}}, clip = {horizontal = true}}) {
		label(shown, color, size, font, .None)
	}
	if shown != text && hovered(eid) {
		tooltip(text, font)
	}
}

// ---- parts ------------------------------------------------------------------------------------

// The source's folders: a click shows what is in one and under it.
browser_folders :: proc(b: ^Browser, catalog: ^importer.Catalog) {
	t := ui.theme
	if clay.UI(clay.ID(browser_id(b, "folders")))({
		layout = {sizing = {fixed(BROWSER_FOLDERS_WIDTH), grow()}, padding = pad(SPACE_3, SPACE_3), childGap = pxu(SPACE_1), layoutDirection = .TopToBottom},
		backgroundColor = t.surface,
		border = {color = t.border, width = {right = 1}},
		clip = {vertical = true, horizontal = true, childOffset = clay.GetScrollOffset()},
	}) {
		label("Folders", t.text_muted, SIZE_SMALL, .Semibold, .None)
		folder_row :: proc(b: ^Browser, index: u32, text: string, depth: int, selected: bool) -> bool {
			id := clay.ID(browser_id(b, "folder"), index)
			hit := clicked(id)
			decl := list_row(id, selected)
			decl.layout.padding.left = pxu(SPACE_2 + f32(depth) * SPACE_3)
			if clay.UI(id)(decl) {
				label(text, ui.theme.text, SIZE_SMALL, wrap = .None)
			}
			return hit
		}
		if folder_row(b, 0, "All assets", 0, b.folder == "") {
			delete(b.folder)
			b.folder = ""
		}
		for f, i in catalog.folders {
			depth := strings.count(f, "/")
			name := f
			if slash := strings.last_index_byte(f, '/'); slash >= 0 {
				name = f[slash + 1:]
			}
			if folder_row(b, u32(i + 1), name, depth, b.folder == f) {
				delete(b.folder)
				b.folder = strings.clone(f, ui.ctx.allocator)
			}
		}
	}
}

// Where a source is dropped before one is open, and what it can be.
browser_empty :: proc(b: ^Browser, text: string, title := "No source yet") {
	t := ui.theme
	if clay.UI(clay.ID(browser_id(b, "drop")))({
		layout = {sizing = {grow(), fit()}, padding = pad(SPACE_4, SPACE_6), childGap = pxu(SPACE_2), layoutDirection = .TopToBottom, childAlignment = {x = .Center}},
		backgroundColor = ui.dragging ? t.selection : t.background,
		cornerRadius = clay.CornerRadiusAll(px(CORNER)),
		border = {color = ui.dragging ? t.focus : t.border_strong, width = clay.BorderOutside(1)},
	}) {
		heading(title)
		label(text, t.text_muted, SIZE_SMALL)
	}
}

// The search and the kind filters with their counts, flowing onto as many
// rows as the room (logical) needs, then the counts and the selection links.
browser_filters :: proc(b: ^Browser, catalog: ^importer.Catalog, width: f32) {
	t := ui.theme
	SEARCH :: 240
	room := px(width)
	gap := px(SPACE_3)
	kinds := make([dynamic]importer.Asset_Kind, context.temp_allocator)
	texts := make([dynamic]string, context.temp_allocator)
	row_of := make([dynamic]int, context.temp_allocator)
	x, line := px(SEARCH), 0
	for kind in importer.Asset_Kind {
		count := catalog.counts[kind]
		if count == 0 {
			continue
		}
		text := fmt.tprintf("%s %d", importer.ASSET_KIND_NAMES[kind], count)
		w := px(16 + SPACE_1) + text_width(text, .Regular, pxu(SIZE_SMALL))
		if x + gap + w > room {
			line += 1
			x = w
		} else {
			x += gap + w
		}
		append(&kinds, kind)
		append(&texts, text)
		append(&row_of, line)
	}
	for r in 0 ..= line {
		if row(SPACE_3) {
			if r == 0 {
				if clay.UI()({layout = {sizing = {fixed(SEARCH), fit()}}}) {
					_ = field(browser_id(b, "search"), &b.search, "Search name or path")
				}
			}
			for kind, k in kinds {
				if row_of[k] != r {
					continue
				}
				if clay.UI()({layout = {sizing = {fit(), fit()}, childGap = pxu(SPACE_1), childAlignment = {y = .Center}}}) {
					on := kind in b.kinds
					if checkbox(browser_id(b, "kind"), &on, index = u32(kind)) {
						if on {
							b.kinds += {kind}
						} else {
							b.kinds -= {kind}
						}
					}
					label(texts[k], t.text, SIZE_SMALL, wrap = .None)
				}
			}
		}
	}
	if row(SPACE_2) {
		shown := browser_shown(b, catalog)
		ids, _ := browser_chosen(b, catalog)
		label(fmt.tprintf("%d shown, %d chosen", len(shown), len(ids)), t.text_muted, SIZE_SMALL, wrap = .None)
		if link(browser_id(b, "select-all"), "Select all shown", size = SIZE_SMALL) {
			browser_select_shown(b, catalog, true)
		}
		if link(browser_id(b, "select-none"), "Clear selection", size = SIZE_SMALL) {
			for &c in b.chosen {
				c = false
			}
		}
		if b.kinds != {} || len(field_text(&b.search)) > 0 || b.folder != "" {
			if link(browser_id(b, "clear-filter"), "Clear filter", size = SIZE_SMALL) {
				b.kinds = {}
				field_set(&b.search, "")
				delete(b.folder)
				b.folder = ""
			}
		}
	}
}

// The rows: a sortable header, then only the rows in view laid out (they
// ask for their thumbnails), with help under them.
browser_list :: proc(b: ^Browser, catalog: ^importer.Catalog, room: f32, help: string) {
	t := ui.theme
	shown := browser_shown(b, catalog)
	if len(shown) == 0 {
		if column(SPACE_2) {
			heading("No asset matches the filter")
			muted("Clear the filter, or choose another folder.", SIZE_SMALL)
		}
		return
	}
	list := clay.ID(browser_id(b, "list"))
	focused, _ := list_keys(list, &b.cursor, len(shown))
	if focused && b.cursor >= 0 && key_pressed(sdl.K_SPACE) {
		i := shown[b.cursor]
		b.chosen[i] = !b.chosen[i]
	}
	// Columns as the room allows: Path from 900, Triangles from 620 (the
	// side panel has both); the name takes the rest, the folder under it
	// when Path is not a column.
	with_path := room >= 900
	with_triangles := room >= 620
	columns: f32 = 110 + 72 + SPACE_3 * 4
	if with_triangles {
		columns += 80 + SPACE_3
	}
	if with_path {
		columns += 260 + SPACE_3
	}
	name_width := max(room - (16 + BROWSER_THUMB) - columns - 2 * SPACE_3 - 2, 80)
	// Headers over the rows' cells (the rows' padding and the list's edge):
	// a click sorts by one, again turns the order round.
	if clay.UI()({layout = {sizing = {grow(), fit()}, padding = {left = u16(px(SPACE_3) + 1), right = u16(px(SPACE_3) + 1)}, childGap = pxu(SPACE_3), childAlignment = {y = .Center}}}) {
		if clay.UI()({layout = {sizing = {fixed(16 + SPACE_3 + BROWSER_THUMB), fit()}}}) {}
		head :: proc(b: ^Browser, text: string, key: importer.Sort_Key, width: f32) {
			id := clay.ID(browser_id(b, "sort"), u32(key))
			if clicked(id) {
				if b.sort == key {
					b.descending = !b.descending
				} else {
					b.sort, b.descending = key, false
				}
			}
			arrow := b.sort == key ? (b.descending ? " ↓" : " ↑") : ""
			if clay.UI(id)({layout = {sizing = {width > 0 ? fixed(width) : grow(), fit()}}}) {
				label(fmt.tprintf("%s%s", text, arrow), ui.theme.text_muted, SIZE_SMALL, .Semibold, .None)
			}
		}
		head(b, "Name", .Name, 0)
		head(b, "Type", .Kind, 110)
		if with_triangles {
			head(b, "Triangles", .Triangles, 80)
		}
		head(b, "Size", .Size, 72)
		if with_path {
			head(b, "Path", .Path, 260)
		}
	}
	if clay.UI(list)({
		layout = {sizing = {grow(), grow()}, layoutDirection = .TopToBottom},
		border = list_frame(focused),
		cornerRadius = clay.CornerRadiusAll(px(CORNER)),
		clip = {vertical = true, childOffset = clay.GetScrollOffset()},
	}) {
		row_height := px(BROWSER_THUMB) + 2 * px(SPACE_1)
		scrolled := -clay.GetScrollOffset().y
		tall := ui.height
		if data := clay.GetElementData(list); data.found {
			tall = data.boundingBox.height
		}
		first := clamp(int(scrolled / row_height), 0, len(shown))
		last := clamp(first + int(tall / row_height) + 2, first, len(shown))
		if first > 0 {
			if clay.UI()({layout = {sizing = {grow(), clay.SizingFixed(f32(first) * row_height)}}}) {}
		}
		mods := sdl.GetModState()
		row_id := browser_id(b, "row")
		for r in first ..< last {
			i := shown[r]
			a := catalog.assets[i]
			if b.thumb_state[i] == 0 {
				append(&b.wanted, i)
			}
			id := clay.ID(row_id, u32(r))
			if clicked(id) {
				switch {
				case mods & sdl.KMOD_SHIFT != {} && b.anchor >= 0:
					lo, hi := min(b.anchor, r), max(b.anchor, r)
					for k in lo ..= hi {
						if k < len(shown) && catalog.assets[shown[k]].kind in importer.IMPORTABLE_KINDS {
							b.chosen[shown[k]] = true
						}
					}
				case mods & sdl.KMOD_CTRL != {}:
					b.chosen[i] = !b.chosen[i]
					b.anchor = r
				case:
					b.anchor = r
				}
				b.cursor = r
				focus_on(list)
			}
			if clay.UI(id)(list_row(id, b.cursor == r)) {
				importable := a.kind in importer.IMPORTABLE_KINDS
				chosen := b.chosen[i] && importable
				if checkbox(browser_id(b, "choose"), &chosen, enabled = importable, index = u32(i)) {
					b.chosen[i] = chosen
				}
				browser_thumb(b, i)
				if clay.UI()({layout = {sizing = {grow(), fit()}, layoutDirection = .TopToBottom}}) {
					browser_cut(browser_id(b, "row-name"), u32(i), a.name, SIZE_BODY, name_width, importable ? t.text : t.text_muted)
					if !with_path {
						browser_cut(browser_id(b, "row-folder"), u32(i), a.folder, SIZE_SMALL, name_width, t.text_muted, from_start = true)
					}
				}
				browser_cut(browser_id(b, "row-kind"), u32(i), presenters.importer_kind_word(a), SIZE_SMALL, 110, t.text)
				if with_triangles {
					browser_cut(browser_id(b, "row-tris"), u32(i), presenters.triangles_text(a.triangles), SIZE_SMALL, 80, t.text, font = .Mono)
				}
				browser_cut(browser_id(b, "row-size"), u32(i), presenters.size_cell(a.size), SIZE_SMALL, 72, t.text, font = .Mono)
				if with_path {
					browser_cut(browser_id(b, "row-path"), u32(i), a.folder, SIZE_SMALL, 260, t.text_muted, from_start = true)
				}
			}
		}
		if last < len(shown) {
			if clay.UI()({layout = {sizing = {grow(), clay.SizingFixed(f32(len(shown) - last) * row_height)}}}) {}
		}
	}
	muted(help, SIZE_SMALL)
}

// A thumbnail in a box of side (logical): a box while it is coming or holds
// an image; an asset with none (an animation, a script) keeps the room empty.
browser_thumb :: proc(b: ^Browser, i: int, side: f32 = BROWSER_THUMB) {
	t := ui.theme
	if b.thumb_state[i] == 2 && b.textures[i] == nil {
		if clay.UI()({layout = {sizing = {fixed(side), fixed(side)}}}) {}
		return
	}
	draw := new(Custom_Draw, context.temp_allocator)
	draw^ = Browser_Draw{browser = b, asset = i}
	if clay.UI()({
		layout = {sizing = {fixed(side), fixed(side)}},
		backgroundColor = t.raised,
		cornerRadius = clay.CornerRadiusAll(px(CORNER)),
		border = {color = t.border, width = clay.BorderOutside(1)},
	}) {
		if clay.UI()({layout = {sizing = {grow(), grow()}}, custom = {customData = draw}}) {}
	}
}

// Draws a thumbnail's texture into its box, fitted and centred.
browser_draw :: proc(box: clay.BoundingBox, d: Browser_Draw) {
	b := d.browser
	if d.asset < 0 || d.asset >= len(b.textures) || b.textures[d.asset] == nil {
		return
	}
	texture := b.textures[d.asset]
	w, h: f32
	_ = sdl.GetTextureSize(texture, &w, &h)
	room := min(box.width, box.height) - 2
	fit := room / max(w, h)
	to := sdl.FRect{box.x + (box.width - w * fit) / 2, box.y + (box.height - h * fit) / 2, w * fit, h * fit}
	_ = sdl.RenderTexture(ui.renderer, texture, nil, &to)
}

// The side panel's asset section: the asset under the cursor, its
// thumbnail larger, then Name, Type, Triangles, Size and the window's rows,
// cut to the panel (width, logical) and whole in a tooltip.
browser_asset_panel :: proc(b: ^Browser, catalog: ^importer.Catalog, width: f32, extra: []Browser_Value) {
	if column(SPACE_2) {
		if panel_heading("Asset") {}
		if catalog == nil || b.cursor < 0 || b.cursor >= len(b.shown) {
			muted("Click a row to see it here.", SIZE_SMALL)
			return
		}
		i := b.shown[b.cursor]
		a := catalog.assets[i]
		if b.thumb_state[i] != 2 || b.textures[i] != nil {
			browser_thumb(b, i, width - 2 * SPACE_4)
		}
		room := width - 2 * SPACE_4 - 72 - SPACE_3
		value_id := browser_id(b, "side-value")
		side_row :: proc(id, key: string, index: u32, value: string, room: f32, from_start := false) {
			if clay.UI()({layout = {sizing = {grow(), fit()}, childGap = pxu(SPACE_3)}}) {
				if clay.UI()({layout = {sizing = {fixed(72), fit()}}}) {
					muted(key)
				}
				browser_cut(id, index, value, SIZE_BODY, room, ui.theme.text, from_start = from_start)
			}
		}
		if column(SPACE_1) {
			side_row(value_id, "Name", 0, a.name, room)
			side_row(value_id, "Type", 1, presenters.importer_kind_word(a), room)
			if a.triangles >= 0 {
				side_row(value_id, "Triangles", 2, presenters.triangles_text(a.triangles), room)
			}
			side_row(value_id, "Size", 3, presenters.size_cell(a.size), room)
			for v, k in extra {
				side_row(value_id, v.key, u32(4 + k), v.value, room, v.from_start)
			}
		}
	}
}

// ---- shot mode --------------------------------------------------------------------------------

// The filter a shot asks for: kinds as --kind, the search, the sort (name,
// type, tris, size or path; -KEY descending).
browser_shot_filter :: proc(b: ^Browser, kind, search, sort: string) {
	if kinds, ok := presenters.parse_asset_kinds(kind); ok && kind != "" {
		b.kinds = kinds
	}
	field_set(&b.search, search)
	if key, ok := presenters.parse_sort_key(strings.trim_prefix(sort, "-")); ok {
		b.sort, b.descending = key, strings.has_prefix(sort, "-")
	}
}

// What a shot chooses once its source is open: the folder shown, the assets
// chosen by name (';' between; "all" for every importable row shown) and the
// row looked at.
browser_shot_choose :: proc(b: ^Browser, catalog: ^importer.Catalog, folder, select, cursor: string) {
	if folder != "" {
		delete(b.folder)
		b.folder = strings.clone(folder, ui.ctx.allocator)
	}
	shown := importer.filter_assets(catalog, browser_filter(b), context.temp_allocator)
	if select == "all" {
		for i in shown {
			b.chosen[i] = catalog.assets[i].kind in importer.IMPORTABLE_KINDS
		}
	} else if select != "" {
		for name in strings.split(select, ";", context.temp_allocator) {
			for i in shown {
				if strings.equal_fold(catalog.assets[i].name, strings.trim_space(name)) {
					b.chosen[i] = true
				}
			}
		}
	}
	browser_shot_cursor(b, cursor, len(shown))
}

// The row a shot looks at, from 0, of rows rows.
browser_shot_cursor :: proc(b: ^Browser, cursor: string, rows: int) {
	if row, ok := strconv.parse_int(cursor); ok && row >= 0 && row < rows {
		b.cursor = row
	}
}
