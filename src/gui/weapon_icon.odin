package main

import "core:fmt"
import "core:mem/virtual"
import "core:strings"

import sdl "vendor:sdl3"

import "../adapters"
import weapon "../domain/weapon"
import "../formats/model"
import "../presenters"
import "../usecases"
import clay "../vendor/clay"

// The Weapon Importer's Icon page: how the weapon shows in a game. Its
// picture in the spawn menu and its icon in the inventory, drawn from the
// weapon or from a picture of the user's own and framed here as they are
// baked, and the spawn menu's category it goes in.

Weapon_Picture_Draw :: struct {
	kind: weapon.Thumbnail_Kind,
}

@(private = "file")
wp: struct {
	kind:      int,
	// The user's picture, read once.
	arena:     virtual.Arena,
	own:       model.Image,
	own_path:  string,
	own_error: string,
	// The picture drawn, and what it was drawn from.
	texture:   ^sdl.Texture,
	drawn_for: int,
	drawn:     weapon.Thumbnail_View,
	drawn_own: string,
	drawn_kind: weapon.Thumbnail_Kind,
	category:  Field,
	category_for: int,
}

weapon_picture_release :: proc() {
	if wp.texture != nil {
		sdl.DestroyTexture(wp.texture)
	}
	virtual.arena_destroy(&wp.arena)
	wp = {}
}

// The page a shot opens on: the spawn menu's picture or the icon.
weapon_picture_kind :: proc(kind: int) {
	wp.kind = clamp(kind, 0, 1)
}

weapon_picture_choose :: proc(path: string) {
	session := weapon_session()
	if session == nil {
		return
	}
	setup := &session.setup
	setup.thumbnail.image = strings.clone(path, ui.ctx.allocator)
	// Whole and upright: a framing made for the weapon is not for it.
	for &view, kind in setup.thumbnail.views {
		view = weapon.THUMBNAIL_DEFAULTS[kind]
		view[.Roll], view[.Zoom], view[.White] = 0, 1, 0
	}
	wp.own_path = ""
	listing_edited(setup)
}

@(private = "file")
listing_edited :: proc(setup: ^weapon.Weapon_Setup) {
	s := &app.weapon
	s.listing_edited = true
	s.thumbnail = {strings.clone(setup.thumbnail.image, ui.ctx.allocator), setup.thumbnail.views}
	s.category = strings.clone(setup.category, ui.ctx.allocator)
	windows[.Weapon].again = true
}

@(private = "file")
picture_read :: proc(path: string) {
	if wp.own_path == path {
		return
	}
	virtual.arena_free_all(&wp.arena)
	allocator := virtual.arena_allocator(&wp.arena)
	wp.own, wp.own_error = {}, ""
	wp.own_path = strings.clone(path, allocator)
	if path != "" {
		wp.own, wp.own_error = usecases.weapon_thumbnail_image(adapters.os_services(), path, allocator)
	}
}

weapon_page_icon :: proc() {
	t := ui.theme
	session := weapon_session()
	if session == nil {
		muted("Open a model to set its thumbnail.")
		return
	}
	setup := &session.setup
	if !weapon.stats_apply(setup.type) {
		section_label("Thumbnail")
		muted("An item is baked without a weapon to list. Choose another type under File.", SIZE_SMALL)
		return
	}
	section_label("Category")
	names := [4]string{"Auto", "Weapons", "Melee", "Utility"}
	chosen := -1
	if setup.category == "" {
		chosen = 0
	}
	for path, i in weapon.CATEGORIES {
		if strings.equal_fold(setup.category, path) {
			chosen = i + 1
		}
	}
	if segmented("weapon-category", names[:], &chosen) {
		setup.category = chosen == 0 ? "" : weapon.CATEGORIES[chosen - 1]
		wp.category_for = 0
		listing_edited(setup)
	}
	if wp.category_for != app.weapon.read_count {
		wp.category_for = app.weapon.read_count
		field_set(&wp.category, setup.category)
	}
	if row(SPACE_2) {
		label("Path", t.text_muted, SIZE_SMALL, wrap = .None)
		if field("weapon-category-path", &wp.category, weapon.category_stock(setup.type)) {
			setup.category = weapon.category_clean(field_text(&wp.category), ui.ctx.allocator)
			listing_edited(setup)
		}
	}
	listed := fmt.tprintf("Listed under %s in sandbox's spawn menu.", weapon.setup_category(setup))
	if chosen < 0 {
		listed = "Sandbox's own menu lists a category of yours under All."
	}
	muted(listed, SIZE_SMALL)
	divider()
	picture_read(setup.thumbnail.image)
	section_label("Thumbnail")
	_ = segmented("weapon-picture-kind", {"Spawn menu", "Inventory"}, &wp.kind)
	kind := weapon.Thumbnail_Kind(wp.kind)
	draw := new(Custom_Draw, context.temp_allocator)
	draw^ = Weapon_Picture_Draw{kind}
	if clay.UI()({layout = {sizing = {grow(), fit()}}, backgroundColor = t.viewport, cornerRadius = clay.CornerRadiusAll(px(CORNER))}) {
		if clay.UI(clay.ID("weapon-picture"))({layout = {sizing = {grow(), fixed(kind == .Menu ? 220 : 140)}}, custom = {customData = draw}}) {}
	}
	own := setup.thumbnail.image != ""
	if row(SPACE_2) {
		if button("weapon-picture-choose", own ? "Change image…" : "Use my own image…") {
			dialog_open_file(.Weapon_Picture)
		}
		if own && button("weapon-picture-auto", "Draw the weapon") {
			setup.thumbnail = weapon.THUMBNAIL_AUTO
			listing_edited(setup)
		}
	}
	if own {
		path_line("weapon-picture-path", setup.thumbnail.image, t.text_muted)
	}
	if wp.own_error != "" {
		if banner(.Error) {
			glyph(.Error)
			banner_body("weapon-picture-error", wp.own_error)
		}
	}
	view := &setup.thumbnail.views[kind]
	changed := false
	for info, value in weapon.THUMBNAIL_VALUES {
		if own && info.weapon {
			continue
		}
		if row(SPACE_2) {
			if value == .White {
				label(info.label, t.text_muted, SIZE_SMALL, wrap = .None)
				if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
				on := view[value] > 0
				if check("weapon-picture-white", "", &on) {
					view[value] = on ? 1 : 0
					changed = true
				}
				continue
			}
			if clay.UI()({layout = {sizing = {fixed(72), fit()}}}) {
				label(info.label, t.text_muted, SIZE_SMALL, wrap = .None)
			}
			if v, moved := slider(fmt.tprintf("weapon-picture-%s", info.key), (view[value] - info.low) / (info.high - info.low)); moved {
				view[value] = weapon.thumbnail_clean(value, info.low + v * (info.high - info.low))
				changed = true
			}
			if clay.UI()({layout = {sizing = {fixed(48), fit()}}}) {
				label(fmt.tprintf("%s%s", presenters.short_number(view[value]), info.unit), t.text_muted, SIZE_SMALL, .Mono, .None)
			}
		}
	}
	if changed {
		listing_edited(setup)
	}
	stock := weapon.THUMBNAIL_DEFAULTS[kind]
	if own {
		stock[.Roll], stock[.Zoom], stock[.White] = 0, 1, 0
	}
	if button("weapon-picture-reset", "Reset framing", enabled = view^ != stock) {
		view^ = stock
		listing_edited(setup)
	}
}

weapon_picture_draw :: proc(box: clay.BoundingBox, d: Weapon_Picture_Draw) {
	session := weapon_session()
	if session == nil {
		return
	}
	size := weapon.THUMBNAIL_SIZES[d.kind]
	view := session.setup.thumbnail.views[d.kind]
	if wp.texture == nil || wp.drawn_for != app.weapon.read_count || wp.drawn != view || wp.drawn_kind != d.kind || wp.drawn_own != wp.own_path {
		image := usecases.weapon_thumbnail_draw(session, app.weapon.shown.weapon.preview.images, wp.own, d.kind, context.temp_allocator)
		if wp.texture != nil {
			sdl.DestroyTexture(wp.texture)
		}
		wp.texture = sdl.CreateTexture(ui.renderer, .RGBA32, .STATIC, i32(size.x), i32(size.y))
		if wp.texture == nil {
			return
		}
		_ = sdl.SetTextureScaleMode(wp.texture, .LINEAR)
		_ = sdl.SetTextureBlendMode(wp.texture, sdl.BLENDMODE_BLEND)
		_ = sdl.UpdateTexture(wp.texture, nil, raw_data(image.pixels), i32(size.x * 4))
		wp.drawn_for, wp.drawn, wp.drawn_kind, wp.drawn_own = app.weapon.read_count, view, d.kind, wp.own_path
	}
	scale := min(box.width / f32(size.x), box.height / f32(size.y))
	w, h := f32(size.x) * scale, f32(size.y) * scale
	to := sdl.FRect{box.x + (box.width - w) / 2, box.y + (box.height - h) / 2, w, h}
	_ = sdl.RenderTexture(ui.renderer, wp.texture, nil, &to)
}
