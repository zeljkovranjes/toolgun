package main

import "core:encoding/endian"
import "core:math"
import "core:os"
import "core:strings"
import "core:unicode/utf8"

import fs "vendor:fontstash"
import sdl "vendor:sdl3"
import stbtt "vendor:stb/truetype"

import clay "../vendor/clay"

// Inter for the interface and JetBrains Mono for paths, idents, commands and
// versions, compiled into the binary (rule FT1).
@(private = "file")
FONT_DATA := [Font][]u8 {
	.Regular  = #load("../../assets/fonts/Inter-Regular.ttf"),
	.Semibold = #load("../../assets/fonts/Inter-SemiBold.ttf"),
	.Mono     = #load("../../assets/fonts/JetBrainsMono-Regular.ttf"),
}

@(private = "file")
ATLAS_SIZE :: 1024

// The glyphs are rasterised once for every window; each window's renderer
// holds its own copy of the atlas, uploaded when generation moves on.
Glyphs :: struct {
	fonts:      fs.FontContext,
	ids:        [Font]int,
	width:      int,
	height:     int,
	rgba:       []u8,
	generation: int,
	// How many of CJK_FONTS were looked for, and those that were there.
	cjk_tried:  int,
	cjk:        [dynamic]int,
}

glyphs: Glyphs

text_init :: proc() {
	fs.Init(&glyphs.fonts, ATLAS_SIZE, ATLAS_SIZE, .TOPLEFT)
	names := [Font]string {
		.Regular  = "Inter",
		.Semibold = "Inter SemiBold",
		.Mono     = "JetBrains Mono",
	}
	for data, font in FONT_DATA {
		glyphs.ids[font] = fs.AddFontMem(&glyphs.fonts, names[font], data, false)
	}
}

// Japanese, Chinese and Korean names (MMD bones) from the system's own fonts:
// too big to compile in, and read only when the first such name is shown. One
// font may lack another's letters, so the next is read when one is missing.
@(private = "file")
cjk_ready :: proc(text: string) {
	if glyphs.cjk_tried == len(CJK_FONTS) {
		return
	}
	paths := CJK_FONTS
	for i := 0; i < len(text); {
		// From U+3000 to U+DFFF and from U+F000 on, by the first byte.
		if b := text[i]; b < 0xe3 || b == 0xee || b >= 0xf0 {
			i += 1
			continue
		}
		letter, size := utf8.decode_rune_in_string(text[i:])
		i += size
		has := false
		for id in glyphs.cjk {
			has ||= stbtt.FindGlyphIndex(&glyphs.fonts.fonts[id].info, letter) != 0
		}
		for !has && glyphs.cjk_tried < len(paths) {
			data, err := os.read_entire_file(paths[glyphs.cjk_tried], context.allocator)
			glyphs.cjk_tried += 1
			if err != nil || !font_whole(data) {
				continue
			}
			cjk := fs.AddFontMem(&glyphs.fonts, "CJK", data, true)
			append(&glyphs.cjk, cjk)
			for id in glyphs.ids {
				fs.AddFallbackFont(&glyphs.fonts, id, cjk)
			}
			has = stbtt.FindGlyphIndex(&glyphs.fonts.fonts[cjk].info, letter) != 0
		}
	}
}

// Whether a font file has all the tables its head lists: the reader below
// trusts them, and a file cut short would end Toolgun.
@(private)
font_whole :: proc(data: []byte) -> bool {
	u32_at :: proc(data: []byte, at: int) -> (value: int, ok: bool) {
		if at < 0 || at + 4 > len(data) {
			return
		}
		v, _ := endian.get_u32(data[at:], .Big)
		return int(v), true
	}
	at := 0
	if len(data) >= 12 && string(data[:4]) == "ttcf" {
		at, _ = u32_at(data, 12)
	}
	if at + 12 > len(data) {
		return false
	}
	count, _ := endian.get_u16(data[at + 4:], .Big)
	for i in 0 ..< int(count) {
		offset, has_offset := u32_at(data, at + 12 + 16 * i + 8)
		length, has_length := u32_at(data, at + 12 + 16 * i + 12)
		if !has_offset || !has_length || offset + length > len(data) {
			return false
		}
	}
	return count > 0
}

@(private = "file")
CJK_FONTS :: [?]string {
	"/usr/share/fonts/noto-cjk/NotoSansCJK-Regular.ttc",
	"/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc",
	"/usr/share/fonts/google-noto-cjk/NotoSansCJK-Regular.ttc",
	"/usr/share/fonts/google-noto-sans-cjk-fonts/NotoSansCJK-Regular.ttc",
	"/usr/share/fonts/truetype/wqy/wqy-microhei.ttc",
	"/usr/share/fonts/truetype/droid/DroidSansFallbackFull.ttf",
	"/usr/share/fonts/truetype/nanum/NanumGothic.ttf",
	"C:/Windows/Fonts/YuGothR.ttc",
	"C:/Windows/Fonts/meiryo.ttc",
	"C:/Windows/Fonts/msgothic.ttc",
	"C:/Windows/Fonts/msyh.ttc",
	"C:/Windows/Fonts/malgun.ttf",
	"/System/Library/Fonts/ヒラギノ角ゴシック W3.ttc",
	"/System/Library/Fonts/Hiragino Sans GB.ttc",
	"/System/Library/Fonts/AppleSDGothicNeo.ttc",
	"/System/Library/Fonts/Supplemental/Arial Unicode.ttf",
	"/Library/Fonts/Arial Unicode.ttf",
}

// Gives the current Clay context the text measure.
text_measure_attach :: proc() {
	clay.SetMeasureTextFunction(measure_text, nil)
}

line_height :: proc(size: f32) -> f32 {
	// Even line boxes keep the baseline stationary between compact rows,
	// property editors and taller strips at the same type size.
	return math.ceil(size / 2) * 2 + 4
}

@(private = "file")
set_font :: proc(font: u16, size: u16) {
	fs.SetFont(&glyphs.fonts, glyphs.ids[Font(font)])
	fs.SetSize(&glyphs.fonts, f32(size))
	fs.SetAlignHorizontal(&glyphs.fonts, .LEFT)
	fs.SetAlignVertical(&glyphs.fonts, .MIDDLE)
}

// The width of a run of text in device pixels.
text_width :: proc(text: string, font: Font, size: u16) -> f32 {
	context.allocator = windows[.Main].ctx.allocator
	cjk_ready(text)
	set_font(u16(font), size)
	return fs.TextBounds(&glyphs.fonts, text)
}

// Search byte counts, rounding each candidate down to whole UTF-8 characters.
// Avoid building a table of every rune offset on each frame of an animation.
fit_run :: proc(text: string, font: Font, size: u16, width: f32, suffix := false) -> string {
	low, high := 0, len(text)
	best := ""
	for low < high {
		mid := (low + high + 1) / 2
		cut := suffix ? len(text) - mid : mid
		for cut > 0 && cut < len(text) && text[cut] & 0xc0 == 0x80 {
			cut += suffix ? 1 : -1
		}
		part := suffix ? text[cut:] : text[:cut]
		if text_width(part, font, size) <= width {
			low, best = mid, part
		} else {
			high = mid - 1
		}
	}
	return best
}

// The longest part of text that fits in width device pixels, with an ellipsis
// where the rest was cut: at the end, or at the start for paths, whose end
// tells them apart.
elide :: proc(text: string, font: Font, size: u16, width: f32, from_start := false) -> string {
	if text_width(text, font, size) <= width {
		return text
	}
	room := width - text_width("…", font, size)
	part := fit_run(text, font, size, room, from_start)
	if from_start {
		return strings.concatenate({"…", part}, context.temp_allocator)
	}
	return strings.concatenate({part, "…"}, context.temp_allocator)
}

// Text cut in its middle to fit width: names that begin alike differ at the end.
elide_middle :: proc(text: string, font: Font, size: u16, width: f32) -> string {
	if text_width(text, font, size) <= width {
		return text
	}
	half := (width - text_width("…", font, size)) / 2
	return strings.concatenate({fit_run(text, font, size, half), "…", fit_run(text, font, size, half, true)}, context.temp_allocator)
}

// Text with every word wider than width broken onto lines of its own, after
// a / or \ where it has one (a path), so text wrapped at its words never runs
// past width. Text that fits is returned as it is.
break_long_words :: proc(text: string, font: Font, size: u16, width: f32) -> string {
	if width <= 0 || text_width(text, font, size) <= width {
		return text
	}
	b := strings.builder_make(context.temp_allocator)
	for word, w in strings.split(text, " ", context.temp_allocator) {
		if w > 0 {
			strings.write_byte(&b, ' ')
		}
		rest := word
		for text_width(rest, font, size) > width {
			// The longest start that fits, cut after its last separator.
			fits := fit_run(rest, font, size, width)
			cut := len(fits)
			for i := cut - 1; i >= 0; i -= 1 {
				if fits[i] == '/' || fits[i] == '\\' {
					cut = i + 1
					break
				}
			}
			if cut == 0 {
				_, cut = utf8.decode_rune_in_string(rest)
			}
			strings.write_string(&b, rest[:cut])
			strings.write_byte(&b, '\n')
			rest = rest[cut:]
		}
		strings.write_string(&b, rest)
	}
	return strings.to_string(b)
}

@(private = "file")
measure_text :: proc "c" (text: clay.StringSlice, config: ^clay.TextElementConfig, user_data: rawptr) -> clay.Dimensions {
	context = windows[.Main].ctx
	s := string(text.chars[:text.length])
	cjk_ready(s)
	set_font(config.fontId, config.fontSize)
	return {fs.TextBounds(&glyphs.fonts, s), f32(config.lineHeight)}
}

// Rasterises every glyph the frame's text needs and uploads the atlas when it
// changed, before anything is drawn.
text_prepare :: proc(commands: ^clay.ClayArray(clay.RenderCommand)) {
	context.allocator = windows[.Main].ctx.allocator
	if ui.kind != .Main {
		// What studio_label writes into a view has no command of its own.
		set_font(u16(STUDIO_FONT), pxu(SIZE_SMALL))
		iter := fs.TextIterInit(&glyphs.fonts, 0, 0, "XYZ0123456789, trianglesfps")
		quad: fs.Quad
		for fs.TextIterNext(&glyphs.fonts, &iter, &quad) {}
	}
	for i in 0 ..< commands.length {
		command := clay.RenderCommandArray_Get(commands, i)
		if command.commandType != .Text {
			continue
		}
		data := command.renderData.text
		set_font(data.fontId, data.fontSize)
		s := string(data.stringContents.chars[:data.stringContents.length])
		iter := fs.TextIterInit(&glyphs.fonts, 0, 0, s)
		quad: fs.Quad
		for fs.TextIterNext(&glyphs.fonts, &iter, &quad) {}
	}

	if glyphs.width != glyphs.fonts.width || glyphs.height != glyphs.fonts.height {
		glyphs.width, glyphs.height = glyphs.fonts.width, glyphs.fonts.height
		delete(glyphs.rgba)
		glyphs.rgba = make([]u8, glyphs.width * glyphs.height * 4)
		atlas_to_rgba()
	} else {
		dirty: [4]f32
		if fs.ValidateTexture(&glyphs.fonts, &dirty) {
			atlas_to_rgba()
		}
	}

	if ui.atlas == nil || ui.atlas_size != {glyphs.width, glyphs.height} {
		if ui.atlas != nil {
			sdl.DestroyTexture(ui.atlas)
		}
		ui.atlas = sdl.CreateTexture(ui.renderer, .RGBA32, .STATIC, i32(glyphs.width), i32(glyphs.height))
		_ = sdl.SetTextureBlendMode(ui.atlas, sdl.BLENDMODE_BLEND)
		ui.atlas_size = {glyphs.width, glyphs.height}
		ui.atlas_generation = -1
	}
	if ui.atlas_generation != glyphs.generation {
		_ = sdl.UpdateTexture(ui.atlas, nil, raw_data(glyphs.rgba), i32(glyphs.width * 4))
		ui.atlas_generation = glyphs.generation
	}
}

// The atlas is one alpha channel; the texture is white with that alpha, tinted
// per vertex with the text's colour.
@(private = "file")
atlas_to_rgba :: proc() {
	for alpha, i in glyphs.fonts.textureData {
		glyphs.rgba[i * 4 + 0] = 255
		glyphs.rgba[i * 4 + 1] = 255
		glyphs.rgba[i * 4 + 2] = 255
		glyphs.rgba[i * 4 + 3] = alpha
	}
	glyphs.generation += 1
}

// Draws one line of text centred in its box's line height.
draw_text :: proc(box: clay.BoundingBox, data: clay.TextRenderData) {
	context.allocator = windows[.Main].ctx.allocator
	set_font(data.fontId, data.fontSize)
	s := string(data.stringContents.chars[:data.stringContents.length])
	color := to_fcolor(data.textColor)
	iter := fs.TextIterInit(&glyphs.fonts, math.round(box.x), math.round(box.y + box.height / 2), s)
	quad: fs.Quad
	// Submit bounded batches from the stack, including for long logs. SDL
	// consumes the vertices on submission, so no per-label arena allocation.
	BATCH :: 96
	vertices: [BATCH * 4]sdl.Vertex = ---
	@(static) indices: [BATCH * 6]i32
	if indices[1] == 0 {
		for i in 0 ..< BATCH {
			base, j := i32(4 * i), 6 * i
			indices[j], indices[j+1], indices[j+2] = base, base + 1, base + 2
			indices[j+3], indices[j+4], indices[j+5] = base, base + 2, base + 3
		}
	}
	count: int
	tracking: f32
	for fs.TextIterNext(&glyphs.fonts, &iter, &quad) {
		quad.x0 += tracking
		quad.x1 += tracking
		tracking += f32(data.letterSpacing)
		if quad.x0 == quad.x1 {
			continue
		}
		base := i32(count * 4)
		vertices[base]     = {{quad.x0, quad.y0}, color, {quad.s0, quad.t0}}
		vertices[base + 1] = {{quad.x1, quad.y0}, color, {quad.s1, quad.t0}}
		vertices[base + 2] = {{quad.x1, quad.y1}, color, {quad.s1, quad.t1}}
		vertices[base + 3] = {{quad.x0, quad.y1}, color, {quad.s0, quad.t1}}
		count += 1
		if count == BATCH {
			_ = sdl.RenderGeometry(ui.renderer, ui.atlas, &vertices[0], BATCH * 4, &indices[0], BATCH * 6)
			count = 0
		}
	}
	if count > 0 {
		_ = sdl.RenderGeometry(ui.renderer, ui.atlas, &vertices[0], i32(count * 4), &indices[0], i32(count * 6))
	}
}

to_fcolor :: proc(c: clay.Color) -> sdl.FColor {
	return {c.r / 255, c.g / 255, c.b / 255, c.a / 255}
}
