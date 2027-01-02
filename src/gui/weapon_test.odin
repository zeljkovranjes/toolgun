package main

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:strings"

import sdl "vendor:sdl3"

import weapon "../domain/weapon"
import "../presenters"
import "../usecases"
import clay "../vendor/clay"

// The Weapon Importer's Test view: the weapon as its player sees it, aimed
// with the pointer at a board a person's size, with the stat sheet as it
// stands. The rules are weapon.Range_Test's; here are the hands, the board
// and the sounds.

@(private = "file")
Test_Action :: enum {
	None,
	Draw,
	Attack,
	Reload,
	Inspect,
}

@(private = "file")
wt: struct {
	on:            bool,
	run:           weapon.Range_Test,
	// The read and type the run started with: another starts it again.
	run_for:       int,
	distance:      f32,
	action:        Test_Action,
	action_from:   f32,
	// The whole reload's length, all its rounds where they go in one by one.
	reload_length: f32,
	reload_heard:  bit_set[weapon.Sound_Action],
	held:          bool,
	// The right button: a click is a heavy attack, longer a block.
	raised:        bool,
	raised_from:   f32,
	// Which of a melee weapon's swings plays.
	swing:         int,
	swung:         f32,
	aim:           [3]f32,
	// What is on the gun, changed under the view, and how far it is brought
	// up to the eye while the right button is held.
	parts:         weapon.Attach_On,
	sighted:       f32,
	pointer:       [2]f32,
	muted:         bool,
	last_tick:     u64,
	// A shot's trigger, held until then.
	script_until:  f32,
	scripted:      bool,
}

@(private = "file")
DISTANCE_LOW :: f32(24)
@(private = "file")
DISTANCE_HIGH :: f32(6000)

weapon_testing :: proc() -> bool {
	return wt.on
}

weapon_test_open :: proc() {
	wt.on = true
	wt.run_for = 0
	weapon_view_first()
	windows[.Weapon].again = true
}

weapon_test_close :: proc() {
	if wt.on {
		wt.on, wt.held = false, false
		weapon_audio_stop()
	}
}

weapon_test_release :: proc() {
	weapon_audio_close()
	wt = {}
}

// The test as a shot runs it, the trigger held for its first seconds.
weapon_test_shot :: proc(seconds, distance: f32, heard: bool) {
	weapon_test_open()
	wt.scripted, wt.script_until, wt.muted = true, seconds, !heard
	wt.distance = distance
}

// Whether time passes in the test: always, but for a shot's once it is done.
weapon_test_running :: proc() -> bool {
	return wt.on && shot.path == "" || weapon_test_shooting()
}

weapon_test_shooting :: proc() -> bool {
	return wt.on && wt.scripted && (wt.run_for == 0 || wt.run.time < wt.script_until)
}

// What is on the gun in the test.
weapon_test_on :: proc() -> weapon.Attach_On {
	return wt.parts
}

weapon_test_aim :: proc() -> f32 {
	return wt.sighted
}

// The stats as the test has them: with what is on the gun, and aimed.
@(private = "file")
weapon_test_stats :: proc(session: ^usecases.Weapon_Session) -> weapon.Weapon_Stats {
	stats := weapon.setup_stats(&session.setup)
	if !weapon.is_firearm(session.setup.type) || len(session.setup.attachments) == 0 {
		return stats
	}
	stats = weapon.attached_stats(stats, session.setup.attachments[:], wt.parts)
	if wt.sighted > 0.5 {
		stats[.Spread_Wide] *= weapon.AIM_SPREAD
		stats[.Spread_Tall] *= weapon.AIM_SPREAD
		stats[.Bloom] *= weapon.AIM_SPREAD
	}
	return stats
}

// The view turned to where the gun is aimed: the board moves, not the gun.
@(private = "file")
test_turned :: proc(c: Camera3) -> Camera3 {
	c := c
	if wt.sighted > 0 && wt.aim.x > 0 {
		c.center += {wt.aim.y, wt.aim.z} / wt.aim.x * c.focal * wt.sighted
	}
	return c
}

@(private = "file")
test_restart :: proc(session: ^usecases.Weapon_Session) {
	if wt.distance <= 0 {
		// Within a swing's reach; across a room for a gun.
		wt.distance = weapon.is_firearm(session.setup.type) ? 240 : 50
	}
	wt.parts, wt.sighted = weapon.attach_fitted(session.setup.attachments[:]), 0
	wt.run = weapon.range_start(weapon_test_stats(session), wt.distance)
	wt.run_for = app.weapon.read_count
	wt.action, wt.action_from, wt.held, wt.raised, wt.swing = .Draw, 0, false, false, -1
	wt.last_tick = sdl.GetTicks()
	if !wt.scripted {
		weapon_audio_play(.Draw, wt.muted)
	}
}

weapon_test_step :: proc(c: Camera3, canvas: clay.ElementId, over: bool) {
	session := weapon_session()
	if session == nil || !weapon.stats_apply(session.setup.type) || session.setup.type == .Throwable {
		return
	}
	if wt.run_for != app.weapon.read_count {
		// Another weapon or type: its own distance, unless one was set.
		if wt.run_for != 0 && !wt.scripted {
			wt.distance = 0
		}
		test_restart(session)
	}
	now := sdl.GetTicks()
	delta := min(f32(now - wt.last_tick) / 1000, 0.1)
	wt.last_tick = now
	stats := weapon_test_stats(session)
	pressed, reload, heavy, blocking := false, false, false, false
	melee := session.setup.type == .Melee
	if wt.scripted {
		if wt.run.time >= wt.script_until {
			return
		}
		wt.aim, wt.held, pressed = {1, 0, 0}, true, true
	} else {
		sighting := !melee && weapon.is_firearm(session.setup.type) && len(session.setup.attachments) > 0 && ui.right_down && (over || wt.sighted > 0) && !wt.run.reloading
		wt.sighted = clamp(wt.sighted + (sighting ? delta : -delta) / 0.16, 0, 1)
		if wt.sighted > 0 {
			move := (ui.pointer - wt.pointer) / c.focal / linalg.lerp(f32(1), weapon_lens_zoom(session), wt.sighted)
			wt.aim += {0, -move.x, -move.y}
		} else if over && !ui.inert {
			d := (ui.pointer - c.center) / c.focal
			wt.aim = {1, -d.x, -d.y}
		} else if wt.aim == {} {
			wt.aim = {1, 0, 0}
		}
		wt.pointer = ui.pointer
		if ui.pressed && over {
			wt.held, pressed = true, true
			focus_on(canvas)
		}
		wt.held &&= ui.down
		reload = !ui.text_input && key_pressed(sdl.K_R)
		if melee {
			// As in the game: let go within a click's time it is a heavy
			// attack, held for longer a block, and at once when it has only
			// the one of them.
			CLICK :: f32(0.2)
			block, strong := stats[.Block] > 0, stats[.Heavy_Damage] > 0
			if ui.right_down && !wt.raised && over {
				wt.raised, wt.raised_from = true, wt.run.time
				heavy = strong && !block
			} else if !ui.right_down && wt.raised {
				wt.raised = false
				heavy = strong && block && wt.run.time - wt.raised_from <= CLICK
			}
			blocking = wt.raised && block && (!strong || wt.run.time - wt.raised_from > CLICK)
			if reload && !blocking && wt.run.time >= wt.run.next {
				wt.action, wt.action_from = .Inspect, wt.run.time
			}
		}
	}
	wt.run.distance = wt.distance
	// Steps finer than any stat's rate, whatever the frames are.
	for delta > 0 {
		step := min(delta, 1.0 / 240)
		delta -= step
		events := weapon.range_step(&wt.run, session.setup.type, stats, step, wt.aim, wt.held, pressed, reload, heavy, blocking)
		if !wt.scripted {
			pressed = false
		}
		reload, heavy = false, false
		test_react(session, stats, events)
	}
	windows[.Weapon].again = true
}

// What an event moves and sounds.
@(private = "file")
test_react :: proc(session: ^usecases.Weapon_Session, stats: weapon.Weapon_Stats, events: bit_set[weapon.Range_Event]) {
	gun := weapon.is_firearm(session.setup.type)
	if .Round_In in events {
		weapon_audio_play(.Round_In, wt.muted)
	}
	if .Reload_End in events && wt.action == .Reload {
		wt.action = .None
	}
	if .Attack in events {
		wt.action, wt.action_from = .Attack, wt.run.time
		// The swings in turn, from the first after a rest.
		wt.swing = wt.run.time - wt.swung > 1.5 ? 0 : (wt.swing + 1) % weapon.MELEE_SWINGS
		wt.swung = wt.run.time
		path, volume := weapon.attach_shot_sound(session.setup.attachments[:], wt.parts)
		if sound := gun ? weapon_attach_sound(path) : nil; sound != nil && sound.error == "" {
			weapon_audio_play_samples(sound.samples, wt.muted, volume)
		} else {
			weapon_audio_play(gun ? .Fire : .Swing, wt.muted)
		}
	}
	if .Dry in events {
		weapon_audio_play(.Dry, wt.muted)
	}
	if .Reload_Start in events {
		wt.action, wt.action_from, wt.reload_heard = .Reload, wt.run.time, {}
		rounds := stats[.One_By_One] > 0 ? min(int(stats[.Clip]) - wt.run.clip, wt.run.spare) : 1
		wt.reload_length = max(stats[.Reload] * f32(max(rounds, 1)), 0.01)
		if weapon_audio_has(.Reload) {
			// One sound for all of it: its parts would play twice.
			weapon_audio_play(.Reload, wt.muted)
			wt.reload_heard = {.Magazine_Out, .Magazine_In, .Bolt}
		}
	}
	if wt.action == .Reload {
		moments := usecases.weapon_reload_moments(session)
		at := (wt.run.time - wt.action_from) / wt.reload_length
		for part in ([]weapon.Sound_Action{.Magazine_Out, .Magazine_In, .Bolt}) {
			if part not_in wt.reload_heard && at >= moments[part] {
				wt.reload_heard += {part}
				weapon_audio_play(part, wt.muted)
			}
		}
	}
}

// The clip the hands and weapon are in now, and where in it: the action's,
// a reload's paced to its stat, else the idle one.
weapon_test_clip :: proc(session: ^usecases.Weapon_Session, asset: ^weapon.Weapon_Asset, idle_time: f32) -> (name: string, seconds: f32, once: bool) {
	animations := session.arms != nil ? session.arms.animations : session.setup.weapon_animations
	find :: proc(animations: map[weapon.Animation_Role]weapon.Animation_Binding, asset: ^weapon.Weapon_Asset, roles: ..weapon.Animation_Role) -> (string, f32) {
		for role in roles {
			if b, ok := animations[role]; ok && b.clip != "" {
				if clip := weapon.find_clip(asset, b.clip); clip != nil {
					return b.clip, f32(weapon.frame_count(clip^)) / (clip.fps > 0 ? clip.fps : 30)
				}
			}
		}
		return "", 0
	}
	since := wt.run.time - wt.action_from
	length: f32
	if wt.run.blocking {
		if name, _ = find(animations, asset, .Block); name != "" {
			return name, idle_time, false
		}
	}
	switch wt.action {
	case .None:
	case .Draw:
		name, length = find(animations, asset, .Draw)
	case .Attack:
		if weapon.is_firearm(session.setup.type) {
			name, length = find(animations, asset, .Fire)
		} else if b, has := animations[wt.run.heavy ? .Attack2 : .Fire]; has && session.arms != nil {
			// The added arms' clips: each swing, then each one's hit.
			at := wt.run.heavy ? int(wt.run.met) : wt.swing + (wt.run.met ? weapon.MELEE_SWINGS : 0)
			name = at == 0 ? b.clip : b.variants[at - 1]
			if clip := weapon.find_clip(asset, name); clip != nil {
				length = f32(weapon.frame_count(clip^)) / clip.fps
			}
		} else {
			name, length = find(animations, asset, .Fire, .Melee)
		}
	case .Inspect:
		name, length = find(animations, asset, .Inspect)
	case .Reload:
		if name, length = find(animations, asset, .Reload, .Tactical_Reload, .Empty_Reload); name != "" {
			return name, since / wt.reload_length * length, true
		}
		// A round at a time: its own clip again for each.
		if name, length = find(animations, asset, .Reload_Insert); name != "" {
			each := max(wt.run.reload_until - wt.run.reload_from, 0.01)
			return name, clamp((wt.run.time - wt.run.reload_from) / each, 0, 1) * length, true
		}
	}
	if name != "" && since < length {
		return name, since, true
	}
	name, _ = find(animations, asset, .Idle, .Fire)
	return name, session.arms == nil && animations[.Idle].clip == "" ? 0 : idle_time, false
}

// Where a weapon with no first-person arms is held up to the eye (X ahead,
// Y left, Z up), kicked by a shot, tipped by a reload or swung.
weapon_test_held :: proc(session: ^usecases.Weapon_Session) -> weapon.XForm {
	since := wt.run.time - wt.action_from
	stats := weapon_test_stats(session)
	contact := session.setup.primary.contact
	turn := weapon.axis_angle
	place :: proc(at: weapon.Vec3, rot: weapon.Quat, contact: weapon.Vec3) -> weapon.XForm {
		return {at - weapon.rotate(rot, contact), rot}
	}
	// Up into view as it is drawn.
	rise := wt.action == .Draw ? 1 - math.smoothstep(f32(0), max(stats[.Deploy], 0.01), since) : 0
	if weapon.is_firearm(session.setup.type) {
		at := weapon.Vec3{16, -6.5, -8 - 10 * rise}
		pitch: f32
		#partial switch wt.action {
		case .Attack:
			kick := math.exp(-since * 14)
			at.x -= 1.6 * kick
			pitch = -4 * kick
		case .Reload:
			dip := math.sin(clamp(since / wt.reload_length, 0, 1) * math.PI)
			at.z -= 2.5 * dip
			pitch = 24 * dip
		}
		return place(at, turn(weapon.UNIT_Y, math.to_radians(pitch)), contact)
	}
	// A melee weapon stands up in the hand; a swing takes it across, from
	// the upper right to the lower left, and brings it back.
	swing: f32
	if wt.action == .Attack {
		length := clamp(stats[.Delay], 0.15, 0.6)
		u := since / length
		switch {
		case u < 0.4:
			swing = math.smoothstep(f32(0), 0.4, u)
		case u < 1:
			swing = 1 - math.smoothstep(f32(0.4), 1, u)
		}
	}
	at := linalg.lerp(weapon.Vec3{17, -9, -9 - 10 * rise}, weapon.Vec3{20, 3, -8}, swing)
	raise := math.to_radians(linalg.lerp(f32(-68), 4, swing))
	across := math.to_radians(linalg.lerp(f32(12), 48, swing))
	return place(at, weapon.q_mul(turn(weapon.UNIT_Z, across), turn(weapon.UNIT_Y, raise)), contact)
}

// ---- the window's parts -----------------------------------------------------------------------

weapon_test_toolbar :: proc() {
	t := ui.theme
	session := weapon_session()
	if session != nil && !weapon.stats_apply(session.setup.type) {
		return
	}
	if clay.UI()(view_strip()) {
		label("Distance", t.text, SIZE_SMALL, .Semibold, .None)
		span := math.ln(DISTANCE_HIGH / DISTANCE_LOW)
		if clay.UI()({layout = {sizing = {fixed(200), fit()}}}) {
			if v, changed := slider("weapon-test-distance", math.ln(max(wt.distance, DISTANCE_LOW) / DISTANCE_LOW) / span); changed {
				wt.distance = math.round(DISTANCE_LOW * math.exp(v * span))
			}
		}
		label(fmt.tprintf("%.0f in · %.1f m", wt.distance, wt.distance * 0.0254), t.text_muted, SIZE_SMALL, .Regular, .None)
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
		if session != nil && (len(app.weapon.shown.weapon.sounds.clips) > 0 || weapon_attach_heard()) {
			on := !wt.muted
			if check("weapon-test-sound", "Sound", &on) {
				wt.muted = !on
				if wt.muted {
					weapon_audio_stop()
				}
			}
		}
		if button("weapon-test-restart", "Restart") && session != nil {
			test_restart(session)
		}
	}
}

weapon_test_legend :: proc() {
	session := weapon_session()
	if session == nil || !weapon.stats_apply(session.setup.type) {
		return
	}
	if clay.UI()({layout = {sizing = {grow(), fit()}, padding = pad(SPACE_3, SPACE_2), childGap = pxu(SPACE_1), layoutDirection = .TopToBottom}, backgroundColor = ui.theme.surface}) {
		if session.setup.type == .Launcher {
			muted("s&box's own weapon fires straight shots, so the rocket is tested as one.", SIZE_SMALL)
		}
		audio := &app.weapon.shown.weapon.sounds
		if list := session.setup.attachments[:]; len(list) > 0 && weapon.is_firearm(session.setup.type) {
			if row(SPACE_1) {
				label("On the gun", ui.theme.text, SIZE_SMALL, .Semibold, .None)
				for slot in weapon.Attach_Slot {
					has := false
					for part in list {
						has |= part.slot == slot
					}
					if !has {
						continue
					}
					i := wt.parts[slot]
					if button("weapon-test-part", i >= 0 && i < len(list) ? list[i].name : fmt.tprintf("No %s", strings.to_lower(weapon.ATTACH_SLOTS[slot].label, context.temp_allocator)), index = u32(slot)) {
						weapon.attach_next(list, &wt.parts, slot)
					}
				}
			}
		}
		if column(2) {
			if text := usecases.weapon_sounds_text(&audio.found); text != "" {
				muted(text, SIZE_SMALL)
			}
			if note := weapon_audio_note(); note != "" {
				muted(note, SIZE_SMALL)
			}
			// Every file, those with the same reason together.
			for skipped, i in audio.found.skipped {
				names := make([dynamic]string, context.temp_allocator)
				said := false
				for other, k in audio.found.skipped {
					if other.reason == skipped.reason {
						said |= k < i
						append(&names, file_name(other.path))
					}
				}
				if !said {
					muted(fmt.tprintf("Left out %s: %s.", strings.join(names[:], ", ", context.temp_allocator), skipped.reason), SIZE_SMALL)
				}
			}
		}
	}
}

@(private = "file")
board_rect :: proc(c: Camera3, distance: f32) -> (rect: sdl.FRect) {
	scale := c.focal / max(distance, 1)
	size := weapon.RANGE_BOARD * scale
	return {c.center.x - size.x / 2, c.center.y - weapon.RANGE_BOARD_MIDDLE * scale - size.y / 2, size.x, size.y}
}

@(private = "file")
fill_rect :: proc(r: sdl.FRect, color: clay.Color) {
	if r.w <= 0 || r.h <= 0 {
		return
	}
	r := r
	_ = sdl.SetRenderDrawBlendMode(ui.renderer, sdl.BLENDMODE_BLEND)
	_ = sdl.SetRenderDrawColor(ui.renderer, u8(color.r), u8(color.g), u8(color.b), u8(color.a))
	_ = sdl.RenderFillRect(ui.renderer, &r)
}

@(private = "file")
range_floor :: proc(c: Camera3, distance: f32) {
	floor := to_fcolor(ui.theme.border)
	for step in 0 ..< 12 {
		z := distance * f32(step + 1) / 6
		y := c.center.y + 60 / z * c.focal
		if y < c.frame.y + c.frame.height {
			stroke({c.frame.x, y}, {c.frame.x + c.frame.width, y}, max(1, px(1)), floor)
		}
	}
}

// Eye height on the board, where a level shot lands.
@(private = "file")
range_rings :: proc(c: Camera3, scale: f32) {
	SIDES :: 48
	middle := [2]f32{c.center.x, c.center.y}
	for radius in ([]f32{8, 4}) {
		for k in 0 ..< SIDES {
			from, to := f32(k) / SIDES * 2 * math.PI, f32(k + 1) / SIDES * 2 * math.PI
			stroke(middle + radius * scale * [2]f32{math.cos(from), math.sin(from)}, middle + radius * scale * [2]f32{math.cos(to), math.sin(to)}, max(1, px(1)), to_fcolor(ui.theme.text_muted))
		}
	}
}

// The floor and an untouched board, to look at through a sight.
weapon_range_scene :: proc(c: Camera3, distance: f32) {
	range_floor(c, distance)
	fill_rect(board_rect(c, distance), ui.theme.border_strong)
	range_rings(c, c.focal / distance)
}

// The floor's lines, the board, its health and the marks on it, drawn under
// the weapon.
weapon_test_board :: proc(view: Camera3, session: ^usecases.Weapon_Session) {
	c := test_turned(view)
	if !weapon.stats_apply(session.setup.type) || wt.run_for == 0 {
		return
	}
	t := ui.theme
	// Within the 16:9 screen, as the weapon is.
	clip: sdl.Rect
	_ = sdl.GetRenderClipRect(ui.renderer, &clip)
	defer if clip.w > 0 && clip.h > 0 {
		_ = sdl.SetRenderClipRect(ui.renderer, &clip)
	} else {
		_ = sdl.SetRenderClipRect(ui.renderer, nil)
	}
	screen := sdl.Rect{i32(c.frame.x), i32(c.frame.y), i32(math.ceil(c.frame.width)), i32(math.ceil(c.frame.height))}
	_ = sdl.SetRenderClipRect(ui.renderer, &screen)
	scale := c.focal / max(wt.distance, 1)
	r := board_rect(c, wt.distance)
	range_floor(c, wt.distance)
	run := &wt.run
	board := t.border_strong
	board.a = run.down ? 60 : 255
	fill_rect(r, board)
	edge := max(1, px(1.5))
	color := to_fcolor(run.down ? t.border_strong : t.text_muted)
	corners := [4][2]f32{{r.x, r.y}, {r.x + r.w, r.y}, {r.x + r.w, r.y + r.h}, {r.x, r.y + r.h}}
	for k in 0 ..< 4 {
		stroke(corners[k], corners[(k + 1) % 4], edge, color)
	}
	range_rings(c, scale)
	if !run.down {
		bar := sdl.FRect{c.center.x - px(40), r.y - px(12), px(80), px(5)}
		fill_rect(bar, t.border)
		bar.w *= run.health / weapon.RANGE_HEALTH
		fill_rect(bar, run.health > 35 ? t.success : t.error)
	}
	for i in 0 ..< min(run.hole_count, len(run.holes)) {
		hole := run.holes[i]
		at := [2]f32{c.center.x - hole.at.x * scale, c.center.y - (hole.at.y + weapon.RANGE_BOARD_MIDDLE) * scale}
		fresh := run.time - hole.time < 0.12
		disc(at, max(px(2), 0.35 * scale), to_fcolor(fresh ? t.warning : t.text))
	}
}

// The sight at the pointer: its bars stand where the spread now ends.
weapon_test_sight :: proc(c: Camera3) {
	session := weapon_session()
	if session == nil || !weapon.stats_apply(session.setup.type) || wt.run_for == 0 || wt.aim.x <= 0 {
		return
	}
	if wt.sighted > 0.5 {
		// The gun's own sight is looked through.
		return
	}
	at := test_turned(c).center + {-wt.aim.y, -wt.aim.z} / wt.aim.x * c.focal
	color := to_fcolor(ui.theme.accent_text)
	width := max(1.5, px(1.5))
	if weapon.is_firearm(session.setup.type) {
		cone := weapon.range_spread(&wt.run, weapon_test_stats(session))
		gap := [2]f32{math.tan(math.to_radians(cone.x / 2)), math.tan(math.to_radians(cone.y / 2))} * c.focal
		gap = {max(gap.x, px(3)), max(gap.y, px(3))}
		bar := px(7)
		stroke(at - {gap.x + bar, 0}, at - {gap.x, 0}, width, color)
		stroke(at + {gap.x, 0}, at + {gap.x + bar, 0}, width, color)
		stroke(at - {0, gap.y + bar}, at - {0, gap.y}, width, color)
		stroke(at + {0, gap.y}, at + {0, gap.y + bar}, width, color)
	} else {
		ring(at, px(7), width, color)
	}
	disc(at, max(1.5, px(1.5)), color)
}

// The magazine, what the attacks came to, and the last hit's damage.
weapon_test_hud :: proc(session: ^usecases.Weapon_Session, c: Camera3, box: clay.BoundingBox) {
	if !weapon.stats_apply(session.setup.type) || wt.run_for == 0 {
		return
	}
	t := ui.theme
	run := &wt.run
	gun := weapon.is_firearm(session.setup.type)
	corner := [2]f32{c.frame.x - box.x + px(SPACE_2), c.frame.y - box.y + px(SPACE_2)}
	if clay.UI(clay.ID("weapon-test-hud"))({
		layout = {sizing = {fit(), fit()}, padding = pad(SPACE_2, SPACE_1), childGap = pxu(2), layoutDirection = .TopToBottom},
		floating = {attachTo = .Parent, attachment = {element = .LeftTop, parent = .LeftTop}, offset = {corner.x, corner.y}, pointerCaptureMode = .Passthrough},
		backgroundColor = t.raised,
		cornerRadius = clay.CornerRadiusAll(px(CORNER)),
	}) {
		if gun {
			label(run.reloading ? fmt.tprintf("%d / %d  Reloading", run.clip, run.spare) : fmt.tprintf("%d / %d", run.clip, run.spare), run.clip == 0 ? t.error : t.text, SIZE_BODY, .Semibold, .None)
			label(fmt.tprintf("%s · %d of %d hit", presenters.plural(run.attacks, "shot", "shots"), run.landed, run.bullets), t.text_muted, SIZE_SMALL, wrap = .None)
		} else {
			label(fmt.tprintf("%s · %d hit", presenters.plural(run.attacks, "swing", "swings"), run.landed), t.text, SIZE_BODY, .Semibold, .None)
		}
		label(fmt.tprintf("%.0f damage", run.damage), t.text_muted, SIZE_SMALL, wrap = .None)
		if run.kill_seconds >= 0 {
			label(fmt.tprintf("Down in %.2f s", run.kill_seconds), t.success, SIZE_SMALL, .Semibold, .None)
		}
		if gun && run.clip == 0 && run.spare == 0 {
			label("Out of ammo: Restart fills it", t.warning, SIZE_SMALL, wrap = .None)
		}
		if run.attacks > 0 && run.landed == 0 && wt.distance > weapon_test_stats(session)[.Range] {
			label("The board is out of reach", t.warning, SIZE_SMALL, wrap = .None)
		}
	}
	since := run.time - run.last_hit
	if since < 0.7 {
		r := board_rect(test_turned(c), wt.distance)
		at := [2]f32{r.x + r.w + px(10), max(r.y, c.frame.y + px(8)) - px(18) * since}
		if clay.UI(clay.ID("weapon-test-damage"))({
			layout = {sizing = {fit(), fit()}},
			floating = {attachTo = .Parent, attachment = {element = .LeftTop, parent = .LeftTop}, offset = {at.x - box.x, at.y - box.y}, pointerCaptureMode = .Passthrough},
		}) {
			label(fmt.tprintf("-%s", presenters.short_number(run.last_damage)), t.error, SIZE_BODY, .Semibold, .None)
		}
	}
}
