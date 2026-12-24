package weapon

import "core:fmt"
import "core:reflect"
import "core:strconv"
import "core:strings"

import "../../jsondoc"

// <name>.weapon.json, read and written in the library's format (System.Text.Json
// with PascalCase members and enums as their names), so setups move between
// the library and toolgun unchanged.

// An enum value's JSON name: its Odin name without underscores (Ads_Fire -> AdsFire).
enum_json_name :: proc(v: $T) -> string {
	name := reflect.enum_string(v)
	if strings.index_byte(name, '_') < 0 {
		return name
	}
	s, _ := strings.remove_all(name, "_", context.temp_allocator)
	return s
}

enum_from_json :: proc($T: typeid, s: string) -> (T, bool) {
	for f in reflect.enum_fields_zipped(T) {
		n, _ := strings.remove_all(f.name, "_", context.temp_allocator)
		if strings.equal_fold(n, s) {
			return T(f.value), true
		}
	}
	return {}, false
}

// ---- writing ----

@(private = "file")
num :: proc(v: f32) -> jsondoc.Value {
	buf: [32]byte
	s := strconv.write_float(buf[:], f64(v), 'g', -1, 32)
	if s[0] == '+' {
		s = s[1:]
	}
	return jsondoc.Number(strings.clone(s))
}

@(private = "file")
int_v :: proc(v: int) -> jsondoc.Value {
	return jsondoc.Number(fmt.aprint(v))
}

@(private = "file")
arr :: proc(vs: ..f32) -> jsondoc.Value {
	a := make(jsondoc.Array, 0, len(vs))
	for v in vs {
		append(&a, num(v))
	}
	return a
}

@(private = "file")
v3 :: proc(v: Vec3) -> jsondoc.Value {return arr(v.x, v.y, v.z)}
@(private = "file")
q4 :: proc(q: Quat) -> jsondoc.Value {return arr(q.x, q.y, q.z, q.w)}
@(private = "file")
x7 :: proc(x: XForm) -> jsondoc.Value {return arr(x.pos.x, x.pos.y, x.pos.z, x.rot.x, x.rot.y, x.rot.z, x.rot.w)}

@(private = "file")
put :: proc(o: ^jsondoc.Object, key: string, v: jsondoc.Value) {
	append(o, jsondoc.Member{key, v})
}

@(private = "file")
strs :: proc(list: []string) -> jsondoc.Value {
	a := make(jsondoc.Array, 0, len(list))
	for s in list {
		append(&a, s)
	}
	return a
}

@(private = "file")
point_json :: proc(p: Point_Setup) -> jsondoc.Value {
	o := make(jsondoc.Object)
	put(&o, "Bone", p.bone)
	put(&o, "Position", v3(p.position))
	put(&o, "Rotation", q4(p.rotation))
	put(&o, "Canonical", v3(p.canonical))
	put(&o, "Confidence", num(p.confidence))
	put(&o, "Manual", p.manual)
	return o
}

@(private = "file")
grip_json :: proc(g: Grip_Setup) -> jsondoc.Value {
	o := make(jsondoc.Object)
	put(&o, "Style", enum_json_name(g.style))
	put(&o, "Contact", v3(g.contact))
	put(&o, "Normal", v3(g.normal))
	put(&o, "Axis", v3(g.axis))
	put(&o, "Confidence", num(g.confidence))
	put(&o, "Reason", g.reason)
	put(&o, "Manual", g.manual)
	if p, ok := g.pose.?; ok {
		po := make(jsondoc.Object)
		put(&po, "WristPosition", v3(p.wrist_position))
		put(&po, "WristRotation", q4(p.wrist_rotation))
		flex := make(jsondoc.Object)
		spread := make(jsondoc.Object)
		for f in Finger_Kind {
			if f in p.has {
				put(&flex, enum_json_name(f), arr(..p.flex[f][:p.flex_count[f]]))
				put(&spread, enum_json_name(f), num(p.spread[f]))
			}
		}
		put(&po, "Flex", flex)
		put(&po, "Spread", spread)
		put(&po, "ThumbOpposition", num(p.thumb_opposition))
		put(&o, "Pose", po)
	}
	put(&o, "Preset", g.preset)
	put(&o, "Enabled", g.enabled)
	return o
}

grip_preset_json :: proc(p: Grip_Preset) -> jsondoc.Value {
	o := make(jsondoc.Object)
	put(&o, "Name", p.name)
	put(&o, "Source", p.source)
	put(&o, "Side", enum_json_name(p.side))
	put(&o, "Style", enum_json_name(p.style))
	put(&o, "Palm", v3(p.palm))
	put(&o, "Orientation", q4(p.orientation))
	dirs := make(jsondoc.Object)
	for f in Finger_Kind {
		if f in p.has {
			a := make([dynamic]f32, context.temp_allocator)
			for d in p.directions[f] {
				append(&a, d.x, d.y, d.z)
			}
			put(&dirs, enum_json_name(f), arr(..a[:]))
		}
	}
	put(&o, "Directions", dirs)
	put(&o, "WeaponType", p.weapon_type)
	return o
}

@(private = "file")
key_json :: proc(k: Contact_Key) -> jsondoc.Value {
	o := make(jsondoc.Object)
	put(&o, "Hand", enum_json_name(k.hand))
	put(&o, "Time", num(k.time))
	put(&o, "State", enum_json_name(k.state))
	put(&o, "Blend", num(k.blend))
	if off, ok := k.offset.?; ok {
		put(&o, "Offset", arr(..off[:]))
	}
	put(&o, "Follow", k.follow)
	put(&o, "Target", k.target)
	return o
}

@(private = "file")
fingers_json :: proc(list: []Finger_Rotation) -> jsondoc.Value {
	o := make(jsondoc.Object)
	for f in list {
		put(&o, f.bone, q4(f.rotation))
	}
	return o
}

@(private = "file")
THUMBNAIL_KEYS := [Thumbnail_Kind]string{.Menu = "Menu", .Icon = "Icon"}

// The setup as the library writes it.
setup_to_json :: proc(s: ^Weapon_Setup, allocator := context.allocator) -> string {
	context.allocator = context.temp_allocator
	o := make(jsondoc.Object)
	put(&o, "Version", int_v(s.version))
	put(&o, "Name", s.name)
	put(&o, "Source", s.source)
	put(&o, "SourceHash", s.source_hash)
	put(&o, "OutputFolder", s.output_folder)
	put(&o, "Type", enum_json_name(s.type))
	put(&o, "TypeManual", s.type_manual)
	put(&o, "HoldType", int_v(s.hold_type))
	put(&o, "HoldTypeManual", s.hold_type_manual)
	put(&o, "ModelRotation", q4(s.model_rotation))
	put(&o, "Scale", num(s.scale))
	put(&o, "OrientationManual", s.orientation_manual)
	put(&o, "ScaleManual", s.scale_manual)
	put(&o, "ScaleFit", enum_json_name(s.scale_fit))
	put(&o, "ReferenceClip", s.reference_clip)
	put(&o, "ReferenceFrame", int_v(s.reference_frame))
	put(&o, "RootBone", s.root_bone)
	put(&o, "AttachTextures", s.attach_textures)
	tc := make(jsondoc.Object)
	for k, v in s.texture_choices {
		put(&tc, k, v)
	}
	put(&o, "TextureChoices", tc)
	parts := make(jsondoc.Array)
	for p in s.parts {
		po := make(jsondoc.Object)
		put(&po, "Kind", enum_json_name(p.kind))
		put(&po, "Bone", p.bone)
		put(&po, "Meshes", strs(p.meshes[:]))
		put(&po, "Confidence", num(p.confidence))
		put(&po, "Manual", p.manual)
		put(&po, "Center", v3(p.center))
		append(&parts, po)
	}
	put(&o, "Parts", parts)
	if m, ok := s.muzzle.?; ok {put(&o, "Muzzle", point_json(m))}
	if e, ok := s.eject.?; ok {put(&o, "Eject", point_json(e))}
	put(&o, "Primary", grip_json(s.primary))
	if g, ok := s.support.?; ok {put(&o, "Support", grip_json(g))}
	put(&o, "UseSupportHand", s.use_support_hand)
	put(&o, "IndexOnTrigger", s.index_on_trigger)
	wa := make(jsondoc.Object)
	tp := make(jsondoc.Object)
	secs := make(jsondoc.Object)
	corrected := make(jsondoc.Object)
	contacts := make(jsondoc.Object)
	for role in Animation_Role {
		name := enum_json_name(role)
		if b, ok := s.weapon_animations[role]; ok {
			bo := make(jsondoc.Object)
			put(&bo, "Clip", b.clip)
			if len(b.variants) > 0 {
				put(&bo, "Variants", strs(b.variants[:]))
			}
			put(&bo, "Confidence", num(b.confidence))
			put(&bo, "Manual", b.manual)
			put(&wa, name, bo)
		}
		if c, ok := s.third_person[role]; ok {
			co := make(jsondoc.Object)
			put(&co, "Source", enum_json_name(c.source))
			put(&co, "Model", c.model)
			put(&co, "Sequence", c.sequence)
			if len(c.variants) > 0 {
				put(&co, "Variants", strs(c.variants[:]))
			}
			put(&co, "Manual", c.manual)
			put(&tp, name, co)
		}
		if v, ok := s.action_seconds[role]; ok {put(&secs, name, num(v))}
		if v, ok := s.corrected_clips[role]; ok {put(&corrected, name, v)}
		if t, ok := s.contacts[role]; ok {
			to := make(jsondoc.Object)
			keys := make(jsondoc.Array)
			for k in t.keys {
				append(&keys, key_json(k))
			}
			put(&to, "Keys", keys)
			put(&to, "Generated", t.generated)
			put(&to, "Note", t.note)
			put(&contacts, name, to)
		}
	}
	put(&o, "WeaponAnimations", wa)
	put(&o, "ThirdPerson", tp)
	put(&o, "StockStyle", enum_json_name(s.stock_style))
	put(&o, "StockStyleManual", s.stock_style_manual)
	put(&o, "Dual", s.dual)
	put(&o, "DualManual", s.dual_manual)
	put(&o, "ActionSeconds", secs)
	put(&o, "ActionSecondsKey", s.action_seconds_key)
	put(&o, "ExportFirstPerson", s.export_first_person)
	eye := make(jsondoc.Object)
	put(&eye, "Manual", s.eye_manual)
	put(&eye, "Position", v3(s.eye_position))
	put(&eye, "Angles", v3(s.eye_angles))
	put(&eye, "FieldOfView", num(s.eye_fov))
	put(&o, "ToolgunFirstPersonEye", eye)
	stats := make(jsondoc.Object)
	for stat in s.stats_set {
		put(&stats, STATS[stat].key, num(s.stats[stat]))
	}
	put(&o, "ToolgunStats", stats)
	pictures := make(jsondoc.Object)
	put(&pictures, "Image", s.thumbnail.image)
	for name, kind in THUMBNAIL_KEYS {
		view := make(jsondoc.Object)
		for info, value in THUMBNAIL_VALUES {
			put(&view, info.key, num(s.thumbnail.views[kind][value]))
		}
		put(&pictures, name, view)
	}
	put(&o, "ToolgunThumbnail", pictures)
	put(&o, "ToolgunCategory", s.category)
	sounds := make(jsondoc.Object)
	for choice, action in s.sounds {
		if choice.use == .Auto {
			continue
		}
		list := make(jsondoc.Array)
		for file in choice.files {
			append(&list, file)
		}
		one := make(jsondoc.Object)
		put(&one, "Use", fmt.tprint(choice.use))
		put(&one, "Files", list)
		put(&sounds, SOUND_ACTIONS[action].key, one)
	}
	put(&o, "ToolgunSounds", sounds)
	effects := make(jsondoc.Object)
	for effect, kind in s.effects {
		one := make(jsondoc.Object)
		put(&one, "Use", fmt.tprint(effect.use))
		put(&one, "Prefab", effect.prefab)
		put(&effects, EFFECT_KEYS[kind][0], one)
	}
	put(&o, "ToolgunEffects", effects)
	throw := make(jsondoc.Object)
	put(&throw, "Kind", THROW_KINDS[s.throw_kind][0])
	put(&throw, "Manual", s.throw_manual)
	put(&o, "ToolgunThrow", throw)
	skins := make(jsondoc.Array)
	for skin in s.skins {
		one := make(jsondoc.Object)
		put(&one, "Name", skin.name)
		put(&one, "Source", skin.source)
		put(&one, "Tint", v3(skin.tint))
		put(&one, "Material", skin.material)
		put(&one, "First", skin.first)
		append(&skins, one)
	}
	put(&o, "ToolgunSkins", skins)
	character := make(jsondoc.Object)
	put(&character, "Use", fmt.tprint(s.character_files_use))
	files := make(jsondoc.Array)
	for file in s.character_files {
		append(&files, file)
	}
	put(&character, "Files", files)
	put(&o, "ToolgunCharacterAnimations", character)
	attached := make(jsondoc.Array)
	for part in s.attachments {
		p := make(jsondoc.Object)
		put(&p, "Name", part.name)
		put(&p, "Source", part.source)
		put(&p, "Slot", ATTACH_SLOTS[part.slot].key)
		put(&p, "Effect", ATTACH_EFFECTS[part.effect][0])
		put(&p, "Fitted", part.fitted)
		put(&p, "Offset", v3(part.offset))
		put(&p, "Angles", v3(part.angles))
		put(&p, "Scale", num(part.scale))
		put(&p, "Color", v3(part.color))
		put(&p, "Aim", num(part.aim))
		put(&p, "ShotSound", part.sound)
		put(&p, "ScopeView", SCOPE_VIEWS[part.view][0])
		put(&p, "LensMove", v3(part.lens_move))
		put(&p, "LensSize", num(part.lens_size))
		put(&p, "LensModel", part.lens_file)
		put(&p, "Reticle", RETICLES[part.look.reticle][0])
		put(&p, "ReticleImage", part.look.image)
		put(&p, "ReticleSize", num(part.look.size))
		put(&p, "ReticleLine", num(part.look.line))
		put(&p, "LensRim", num(part.look.rim))
		put(&p, "LensTint", v3(part.look.tint))
		put(&p, "Night", NIGHT_STYLES[part.night.style][0])
		put(&p, "NightColor", v3(part.night.color))
		put(&p, "NightBrightness", num(part.night.brightness))
		put(&p, "NightContrast", num(part.night.contrast))
		put(&p, "NightGrain", num(part.night.grain))
		put(&p, "NightImage", part.night.image)
		changes := make(jsondoc.Object)
		for info, stat in ATTACH_STATS {
			if part.stats[stat] != 0 {
				put(&changes, info.key, num(part.stats[stat]))
			}
		}
		put(&p, "Stats", changes)
		append(&attached, p)
	}
	put(&o, "ToolgunAttachments", attached)
	put(&o, "ArmsSource", s.arms_source)
	splits := make(jsondoc.Object)
	for k, v in s.take_splits {
		a := make(jsondoc.Array)
		for f in v {
			append(&a, int_v(f))
		}
		put(&splits, k, a)
	}
	put(&o, "TakeSplits", splits)
	put(&o, "MaxTextureSize", int_v(s.max_texture_size))
	hashes := make(jsondoc.Object)
	for k, v in s.generated_hashes {
		put(&hashes, k, v)
	}
	put(&o, "GeneratedHashes", hashes)
	put(&o, "ReloadTouchesMagazine", s.reload_touches_magazine)
	put(&o, "BakeCorrectedAnimations", s.bake_corrected_animations)
	put(&o, "UseCorrectedAnimations", s.use_corrected_animations)
	put(&o, "CorrectedModel", s.corrected_model)
	put(&o, "CorrectedClips", corrected)
	learned := make(jsondoc.Array)
	for p in s.learned_grips {
		append(&learned, grip_preset_json(p))
	}
	put(&o, "LearnedGrips", learned)
	put(&o, "Contacts", contacts)
	events := make(jsondoc.Array)
	for e in s.events {
		eo := make(jsondoc.Object)
		put(&eo, "Role", enum_json_name(e.role))
		put(&eo, "Kind", enum_json_name(e.kind))
		put(&eo, "Time", num(e.time))
		put(&eo, "Manual", e.manual)
		append(&events, eo)
	}
	put(&o, "Events", events)
	ik := make(jsondoc.Object)
	put(&ik, "WristPreference", num(s.ik.wrist_preference))
	put(&ik, "WeaponOffsetPosition", v3(s.ik.weapon_offset.pos))
	put(&ik, "WeaponOffsetRotation", q4(s.ik.weapon_offset.rot))
	put(&ik, "Smoothing", num(s.ik.smoothing))
	put(&ik, "ReachSlack", num(s.ik.reach_slack))
	put(&o, "Ik", ik)
	put(&o, "Character", s.character)
	put(&o, "Template", s.template)
	if b, ok := s.baked.?; ok {
		bo := make(jsondoc.Object)
		put(&bo, "Character", b.character)
		put(&bo, "HoldBone", b.hold_bone)
		put(&bo, "WeaponInHold", x7(b.weapon_in_hold))
		put(&bo, "RightHand", x7(b.right_hand))
		if l, has := b.left_hand.?; has {put(&bo, "LeftHand", x7(l))}
		put(&bo, "RightFingers", fingers_json(b.right_fingers[:]))
		put(&bo, "LeftFingers", fingers_json(b.left_fingers[:]))
		if e, has := b.right_elbow.?; has {put(&bo, "RightElbow", v3(e))}
		if e, has := b.left_elbow.?; has {put(&bo, "LeftElbow", v3(e))}
		put(&bo, "Quality", b.quality)
		put(&bo, "SecondWeaponBone", b.second_weapon_bone)
		put(&bo, "SecondHoldBone", b.second_hold_bone)
		if x, has := b.second_in_hold.?; has {put(&bo, "SecondInHold", x7(x))}
		put(&o, "Baked", bo)
	}
	return jsondoc.to_string(o, allocator)
}

// ---- reading ----

@(private = "file")
Reader :: struct {
	o: jsondoc.Object,
}

@(private = "file")
r_get :: proc(o: jsondoc.Object, key: string) -> (jsondoc.Value, bool) {
	v, ok := jsondoc.get(o, key)
	if !ok || v == nil {
		return nil, false
	}
	return v, true
}

@(private = "file")
r_f32 :: proc(o: jsondoc.Object, key: string, def: f32) -> f32 {
	v := r_get(o, key) or_else nil
	if n, ok := v.(jsondoc.Number); ok {
		f, parsed := strconv.parse_f32(string(n))
		if parsed {
			return f
		}
	}
	return def
}

@(private = "file")
r_int :: proc(o: jsondoc.Object, key: string, def: int) -> int {
	v := r_get(o, key) or_else nil
	if n, ok := v.(jsondoc.Number); ok {
		f, parsed := strconv.parse_f64(string(n))
		if parsed {
			return int(f)
		}
	}
	return def
}

@(private = "file")
r_bool :: proc(o: jsondoc.Object, key: string, def: bool) -> bool {
	v := r_get(o, key) or_else nil
	if b, ok := v.(bool); ok {
		return b
	}
	return def
}

@(private = "file")
r_str :: proc(o: jsondoc.Object, key: string) -> string {
	v := r_get(o, key) or_else nil
	if s, ok := v.(string); ok {
		return strings.clone(s)
	}
	return ""
}

@(private = "file")
r_obj :: proc(o: jsondoc.Object, key: string) -> (jsondoc.Object, bool) {
	v := r_get(o, key) or_else nil
	x, ok := v.(jsondoc.Object)
	return x, ok
}

@(private = "file")
nums :: proc(v: jsondoc.Value) -> []f32 {
	a, ok := v.(jsondoc.Array)
	if !ok {
		return nil
	}
	out := make([]f32, len(a), context.temp_allocator)
	for x, i in a {
		if n, is := x.(jsondoc.Number); is {
			out[i], _ = strconv.parse_f32(string(n))
		}
	}
	return out
}

@(private = "file")
r_v3 :: proc(o: jsondoc.Object, key: string, def: Vec3) -> Vec3 {
	a := nums(r_get(o, key) or_else nil)
	return len(a) == 3 ? Vec3{a[0], a[1], a[2]} : def
}

@(private = "file")
r_q :: proc(o: jsondoc.Object, key: string) -> Quat {
	a := nums(r_get(o, key) or_else nil)
	return len(a) == 4 ? q_normalize(quat(a[0], a[1], a[2], a[3])) : QUAT_IDENTITY
}

@(private = "file")
r_x7 :: proc(o: jsondoc.Object, key: string) -> (XForm, bool) {
	a := nums(r_get(o, key) or_else nil)
	if len(a) != 7 {
		return XFORM_IDENTITY, false
	}
	return {{a[0], a[1], a[2]}, q_normalize(quat(a[3], a[4], a[5], a[6]))}, true
}

@(private = "file")
r_enum :: proc(o: jsondoc.Object, key: string, $T: typeid, def: T) -> T {
	v := r_get(o, key) or_else nil
	if s, ok := v.(string); ok {
		if e, found := enum_from_json(T, s); found {
			return e
		}
	}
	return def
}

@(private = "file")
r_strs :: proc(o: jsondoc.Object, key: string) -> [dynamic]string {
	out := make([dynamic]string)
	v := r_get(o, key) or_else nil
	if a, ok := v.(jsondoc.Array); ok {
		for x in a {
			if s, is := x.(string); is {
				append(&out, strings.clone(s))
			}
		}
	}
	return out
}

@(private = "file")
point_read :: proc(o: jsondoc.Object) -> Point_Setup {
	return {bone = r_str(o, "Bone"), position = r_v3(o, "Position", {}), rotation = r_q(o, "Rotation"), canonical = r_v3(o, "Canonical", {}), confidence = r_f32(o, "Confidence", 0), manual = r_bool(o, "Manual", false)}
}

@(private = "file")
grip_read :: proc(o: jsondoc.Object) -> Grip_Setup {
	g := grip_setup_default()
	g.style = r_enum(o, "Style", Grip_Style, .Wrap)
	g.contact = r_v3(o, "Contact", g.contact)
	g.normal = r_v3(o, "Normal", g.normal)
	g.axis = r_v3(o, "Axis", g.axis)
	g.confidence = r_f32(o, "Confidence", 0)
	g.reason = r_str(o, "Reason")
	g.manual = r_bool(o, "Manual", false)
	g.preset = r_str(o, "Preset")
	g.enabled = r_bool(o, "Enabled", true)
	if po, ok := r_obj(o, "Pose"); ok {
		p := Hand_Pose_Setup{wrist_position = r_v3(po, "WristPosition", {}), wrist_rotation = r_q(po, "WristRotation"), thumb_opposition = r_f32(po, "ThumbOpposition", 0)}
		if flex, has := r_obj(po, "Flex"); has {
			for m in flex {
				f, found := enum_from_json(Finger_Kind, m.key)
				if !found {
					continue
				}
				a := nums(m.value)
				p.has += {f}
				p.flex_count[f] = min(len(a), 3)
				for i in 0 ..< p.flex_count[f] {
					p.flex[f][i] = a[i]
				}
			}
		}
		if spread, has := r_obj(po, "Spread"); has {
			for f in Finger_Kind {
				p.spread[f] = r_f32(spread, enum_json_name(f), 0)
			}
		}
		g.pose = p
	}
	return g
}

grip_preset_read :: proc(o: jsondoc.Object) -> Grip_Preset {
	p := Grip_Preset{name = r_str(o, "Name"), source = r_str(o, "Source"), side = r_enum(o, "Side", Side, .Right), style = r_enum(o, "Style", Grip_Style, .Wrap), palm = r_v3(o, "Palm", {}), orientation = r_q(o, "Orientation"), weapon_type = r_str(o, "WeaponType")}
	if dirs, ok := r_obj(o, "Directions"); ok {
		for m in dirs {
			f, found := enum_from_json(Finger_Kind, m.key)
			if !found {
				continue
			}
			a := nums(m.value)
			d := make([]Vec3, len(a) / 3)
			for i in 0 ..< len(d) {
				d[i] = {a[i * 3], a[i * 3 + 1], a[i * 3 + 2]}
			}
			p.directions[f] = d
			p.has += {f}
		}
	}
	return p
}

@(private = "file")
BUILT_IN_GRIPS := #load("data/builtin_grips.json", string)

// The grips the library ships (BuiltInGrips: captured from CC-BY first-person
// packs, AK-74 and Uzi), which every weapon's solve may choose from.
builtin_grips :: proc(allocator := context.allocator) -> []Grip_Preset {
	context.allocator = allocator
	value, _, ok := jsondoc.parse(BUILT_IN_GRIPS)
	out := make([dynamic]Grip_Preset)
	if !ok {
		return out[:]
	}
	for item in value.(jsondoc.Array) or_else nil {
		if o, is_obj := item.(jsondoc.Object); is_obj {
			append(&out, grip_preset_read(o))
		}
	}
	return out[:]
}

@(private = "file")
fingers_read :: proc(o: jsondoc.Object, key: string) -> [dynamic]Finger_Rotation {
	out := make([dynamic]Finger_Rotation)
	f, ok := r_obj(o, key)
	if !ok {
		return out
	}
	for m in f {
		a := nums(m.value)
		if len(a) == 4 {
			append(&out, Finger_Rotation{strings.clone(m.key), q_normalize(quat(a[0], a[1], a[2], a[3]))})
		}
	}
	return out
}

// Reads a setup file. Fails with a reason for broken JSON or a newer version.
setup_from_json :: proc(text: string, allocator := context.allocator) -> (s: Weapon_Setup, err: string, ok: bool) {
	context.allocator = allocator
	value, perr, parsed := jsondoc.parse(text, context.temp_allocator)
	if !parsed {
		return {}, fmt.aprintf("Weapon setup file is not valid JSON: %s", perr), false
	}
	o, is_obj := value.(jsondoc.Object)
	if !is_obj {
		return {}, "Weapon setup file is empty.", false
	}
	s = setup_default()
	s.version = r_int(o, "Version", SETUP_VERSION)
	if s.version > SETUP_VERSION {
		return {}, fmt.aprintf("Weapon setup version %d is newer than this importer (%d).", s.version, SETUP_VERSION), false
	}
	s.name = r_str(o, "Name")
	if s.name == "" {
		s.name = "weapon"
	}
	s.source = r_str(o, "Source")
	s.source_hash = r_str(o, "SourceHash")
	s.output_folder = r_str(o, "OutputFolder")
	s.type = r_enum(o, "Type", Weapon_Type, .Custom)
	s.type_manual = r_bool(o, "TypeManual", false)
	s.hold_type = r_int(o, "HoldType", -1)
	s.hold_type_manual = r_bool(o, "HoldTypeManual", false)
	s.model_rotation = r_q(o, "ModelRotation")
	s.scale = r_f32(o, "Scale", 1)
	s.orientation_manual = r_bool(o, "OrientationManual", false)
	s.scale_manual = r_bool(o, "ScaleManual", false)
	s.scale_fit = r_enum(o, "ScaleFit", Scale_Fit, .Real_World)
	s.reference_clip = r_str(o, "ReferenceClip")
	s.reference_frame = r_int(o, "ReferenceFrame", -1)
	s.root_bone = r_str(o, "RootBone")
	s.attach_textures = r_bool(o, "AttachTextures", true)
	if tc, has := r_obj(o, "TextureChoices"); has {
		for m in tc {
			if v, is := m.value.(string); is {
				s.texture_choices[strings.clone(m.key)] = strings.clone(v)
			}
		}
	}
	if pv, has := r_get(o, "Parts"); has {
		if a, is := pv.(jsondoc.Array); is {
			for x in a {
				po, is_o := x.(jsondoc.Object)
				if !is_o {
					continue
				}
				append(&s.parts, Part_Setup{kind = r_enum(po, "Kind", Part_Kind, .Magazine), bone = r_str(po, "Bone"), meshes = r_strs(po, "Meshes"), confidence = r_f32(po, "Confidence", 0), manual = r_bool(po, "Manual", false), center = r_v3(po, "Center", {})})
			}
		}
	}
	if m, has := r_obj(o, "Muzzle"); has {s.muzzle = point_read(m)}
	if m, has := r_obj(o, "Eject"); has {s.eject = point_read(m)}
	if g, has := r_obj(o, "Primary"); has {s.primary = grip_read(g)}
	if g, has := r_obj(o, "Support"); has {s.support = grip_read(g)}
	s.use_support_hand = r_bool(o, "UseSupportHand", true)
	s.index_on_trigger = r_bool(o, "IndexOnTrigger", true)
	if wa, has := r_obj(o, "WeaponAnimations"); has {
		for m in wa {
			role, found := enum_from_json(Animation_Role, m.key)
			bo, is := m.value.(jsondoc.Object)
			if !found || !is {
				continue
			}
			s.weapon_animations[role] = {clip = r_str(bo, "Clip"), variants = r_strs(bo, "Variants"), confidence = r_f32(bo, "Confidence", 0), manual = r_bool(bo, "Manual", false)}
		}
	}
	if tp, has := r_obj(o, "ThirdPerson"); has {
		for m in tp {
			role, found := enum_from_json(Animation_Role, m.key)
			co, is := m.value.(jsondoc.Object)
			if !found || !is {
				continue
			}
			s.third_person[role] = {source = r_enum(co, "Source", Character_Animation_Source, .Graph), model = r_str(co, "Model"), sequence = r_str(co, "Sequence"), variants = r_strs(co, "Variants"), manual = r_bool(co, "Manual", false)}
		}
	}
	s.stock_style = r_enum(o, "StockStyle", Stock_Style, .None)
	s.stock_style_manual = r_bool(o, "StockStyleManual", false)
	s.dual = r_bool(o, "Dual", false)
	s.dual_manual = r_bool(o, "DualManual", false)
	if secs, has := r_obj(o, "ActionSeconds"); has {
		for m in secs {
			if role, found := enum_from_json(Animation_Role, m.key); found {
				if n, is := m.value.(jsondoc.Number); is {
					s.action_seconds[role], _ = strconv.parse_f32(string(n))
				}
			}
		}
	}
	s.action_seconds_key = r_str(o, "ActionSecondsKey")
	s.export_first_person = r_bool(o, "ExportFirstPerson", true)
	if eye, has := r_obj(o, "ToolgunFirstPersonEye"); has {
		s.eye_manual = r_bool(eye, "Manual", false)
		s.eye_position = r_v3(eye, "Position", {})
		s.eye_angles = r_v3(eye, "Angles", {})
		s.eye_fov = r_f32(eye, "FieldOfView", EYE_DEFAULT_FOV)
	}
	if stats, has := r_obj(o, "ToolgunStats"); has {
		for m in stats {
			if stat, known := stat_from_key(m.key); known {
				stat_set(&s, stat, r_f32(stats, m.key, 0))
			}
		}
	}
	s.thumbnail = THUMBNAIL_AUTO
	if pictures, has := r_obj(o, "ToolgunThumbnail"); has {
		s.thumbnail.image = r_str(pictures, "Image")
		for name, kind in THUMBNAIL_KEYS {
			if view, found := r_obj(pictures, name); found {
				for info, value in THUMBNAIL_VALUES {
					s.thumbnail.views[kind][value] = thumbnail_clean(value, r_f32(view, info.key, THUMBNAIL_DEFAULTS[kind][value]))
				}
			}
		}
	}
	s.category = r_str(o, "ToolgunCategory")
	if sounds, has := r_obj(o, "ToolgunSounds"); has {
		for info, action in SOUND_ACTIONS {
			if one, found := r_obj(sounds, info.key); found {
				s.sounds[action] = {r_enum(one, "Use", Character_Files, .Auto), r_strs(one, "Files")}
			}
		}
	}
	if effects, has := r_obj(o, "ToolgunEffects"); has {
		for names, kind in EFFECT_KEYS {
			if one, found := r_obj(effects, names[0]); found {
				s.effects[kind] = {r_enum(one, "Use", Effect_Use, .Standard), r_str(one, "Prefab")}
			}
		}
	}
	if throw, has := r_obj(o, "ToolgunThrow"); has {
		s.throw_kind = throw_kind_from_key(r_str(throw, "Kind")) or_else .Explode
		s.throw_manual = r_bool(throw, "Manual", false)
	}
	s.skins = make([dynamic]Skin)
	skins_value, _ := jsondoc.get(o, "ToolgunSkins")
	skins, _ := skins_value.(jsondoc.Array)
	for item in skins {
		if one, is_object := item.(jsondoc.Object); is_object {
			append(&s.skins, Skin{r_str(one, "Name"), r_str(one, "Source"), r_v3(one, "Tint", SKIN_WHITE), r_str(one, "Material"), r_bool(one, "First", false)})
		}
	}
	if character, has := r_obj(o, "ToolgunCharacterAnimations"); has {
		s.character_files_use = r_enum(character, "Use", Character_Files, .Auto)
		s.character_files = r_strs(character, "Files")
	}
	s.attachments = make([dynamic]Attachment)
	attached_value, _ := jsondoc.get(o, "ToolgunAttachments")
	attached, _ := attached_value.(jsondoc.Array)
	for item in attached {
		p, is_object := item.(jsondoc.Object)
		if !is_object {
			continue
		}
		part := Attachment {
			name   = r_str(p, "Name"),
			source = r_str(p, "Source"),
			fitted = r_bool(p, "Fitted", false),
			offset = r_v3(p, "Offset", {}),
			angles = r_v3(p, "Angles", {}),
			scale  = clamp(r_f32(p, "Scale", 1), 0.01, 100),
			color  = r_v3(p, "Color", {1, 1, 1}),
			aim    = r_f32(p, "Aim", 0),
			sound  = r_str(p, "ShotSound"),
			view   = r_str(p, "ScopeView") == SCOPE_VIEWS[.Lens][0] ? .Lens : .Screen,
			lens_move = r_v3(p, "LensMove", {}),
			lens_size = clamp(r_f32(p, "LensSize", 0), 0, 20),
			lens_file = r_str(p, "LensModel"),
			look   = {
				image = r_str(p, "ReticleImage"),
				size  = clamp(r_f32(p, "ReticleSize", 1), 0.05, 20),
				line  = clamp(r_f32(p, "ReticleLine", 1), 0.1, 20),
				rim   = clamp(r_f32(p, "LensRim", 1), 0, 2),
				tint  = r_v3(p, "LensTint", {1, 1, 1}),
			},
		}
		part.slot = attach_slot_from_key(r_str(p, "Slot")) or_else .Sight
		part.effect = attach_effect_from_key(r_str(p, "Effect")) or_else .None
		part.night = night_style(.Off)
		for names, style in NIGHT_STYLES {
			if names[0] == r_str(p, "Night") {
				part.night = night_style(style)
			}
		}
		part.night.color = r_v3(p, "NightColor", part.night.color)
		part.night.brightness = clamp(r_f32(p, "NightBrightness", part.night.brightness), 0, 1000)
		part.night.contrast = clamp(r_f32(p, "NightContrast", part.night.contrast), 0, 5)
		part.night.grain = clamp(r_f32(p, "NightGrain", part.night.grain), 0, 1)
		part.night.image = r_str(p, "NightImage")
		for names, style in RETICLES {
			if names[0] == r_str(p, "Reticle") {
				part.look.reticle = style
			}
		}
		if changes, has := r_obj(p, "Stats"); has {
			for info, stat in ATTACH_STATS {
				part.stats[stat] = clamp(r_f32(changes, info.key, 0), stat == .Zoom ? 0 : info.low, info.high)
			}
		}
		append(&s.attachments, part)
	}
	s.arms_source = r_str(o, "ArmsSource")
	if splits, has := r_obj(o, "TakeSplits"); has {
		for m in splits {
			list := make([dynamic]int)
			for f in nums(m.value) {
				append(&list, int(f))
			}
			s.take_splits[strings.clone(m.key)] = list
		}
	}
	s.max_texture_size = r_int(o, "MaxTextureSize", 2048)
	if hashes, has := r_obj(o, "GeneratedHashes"); has {
		for m in hashes {
			if v, is := m.value.(string); is {
				s.generated_hashes[strings.clone(m.key)] = strings.clone(v)
			}
		}
	}
	s.reload_touches_magazine = r_bool(o, "ReloadTouchesMagazine", false)
	s.bake_corrected_animations = r_bool(o, "BakeCorrectedAnimations", true)
	s.use_corrected_animations = r_bool(o, "UseCorrectedAnimations", false)
	s.corrected_model = r_str(o, "CorrectedModel")
	if cc, has := r_obj(o, "CorrectedClips"); has {
		for m in cc {
			if role, found := enum_from_json(Animation_Role, m.key); found {
				if v, is := m.value.(string); is {
					s.corrected_clips[role] = strings.clone(v)
				}
			}
		}
	}
	if lv, has := r_get(o, "LearnedGrips"); has {
		if a, is := lv.(jsondoc.Array); is {
			for x in a {
				if po, is_o := x.(jsondoc.Object); is_o {
					append(&s.learned_grips, grip_preset_read(po))
				}
			}
		}
	}
	if contacts, has := r_obj(o, "Contacts"); has {
		for m in contacts {
			role, found := enum_from_json(Animation_Role, m.key)
			to, is := m.value.(jsondoc.Object)
			if !found || !is {
				continue
			}
			t := Contact_Track{keys = make([dynamic]Contact_Key), generated = r_bool(to, "Generated", false), note = r_str(to, "Note")}
			if kv, has_keys := r_get(to, "Keys"); has_keys {
				if a, is_a := kv.(jsondoc.Array); is_a {
					for x in a {
						ko, is_o := x.(jsondoc.Object)
						if !is_o {
							continue
						}
						k := Contact_Key{hand = r_enum(ko, "Hand", Side, .Left), time = r_f32(ko, "Time", 0), state = r_enum(ko, "State", Contact_State, .Locked), blend = r_f32(ko, "Blend", 0.2), follow = r_str(ko, "Follow"), target = r_str(ko, "Target")}
						if off := nums(r_get(ko, "Offset") or_else nil); len(off) == 7 {
							k.offset = [7]f32{off[0], off[1], off[2], off[3], off[4], off[5], off[6]}
						}
						append(&t.keys, k)
					}
				}
			}
			s.contacts[role] = t
		}
	}
	if ev, has := r_get(o, "Events"); has {
		if a, is := ev.(jsondoc.Array); is {
			for x in a {
				if eo, is_o := x.(jsondoc.Object); is_o {
					append(&s.events, Weapon_Event{role = r_enum(eo, "Role", Animation_Role, .Fire), kind = r_enum(eo, "Kind", Weapon_Event_Kind, .Fire), time = r_f32(eo, "Time", 0), manual = r_bool(eo, "Manual", false)})
				}
			}
		}
	}
	if ik, has := r_obj(o, "Ik"); has {
		s.ik.wrist_preference = r_f32(ik, "WristPreference", 0.35)
		s.ik.weapon_offset = {r_v3(ik, "WeaponOffsetPosition", {}), r_q(ik, "WeaponOffsetRotation")}
		s.ik.smoothing = r_f32(ik, "Smoothing", 0.35)
		s.ik.reach_slack = r_f32(ik, "ReachSlack", 1.5)
	}
	s.character = r_str(o, "Character")
	if s.character == "" {
		s.character = "human"
	}
	s.template = r_str(o, "Template")
	if bo, has := r_obj(o, "Baked"); has {
		b := Baked_Grip{character = r_str(bo, "Character"), hold_bone = r_str(bo, "HoldBone"), quality = r_str(bo, "Quality"), second_weapon_bone = r_str(bo, "SecondWeaponBone"), second_hold_bone = r_str(bo, "SecondHoldBone")}
		if b.hold_bone == "" {
			b.hold_bone = "hold_R"
		}
		b.weapon_in_hold, _ = r_x7(bo, "WeaponInHold")
		b.right_hand, _ = r_x7(bo, "RightHand")
		if l, has_l := r_x7(bo, "LeftHand"); has_l {b.left_hand = l}
		if x, has_x := r_x7(bo, "SecondInHold"); has_x {b.second_in_hold = x}
		if _, has_e := r_get(bo, "RightElbow"); has_e {b.right_elbow = r_v3(bo, "RightElbow", {})}
		if _, has_e := r_get(bo, "LeftElbow"); has_e {b.left_elbow = r_v3(bo, "LeftElbow", {})}
		b.right_fingers = fingers_read(bo, "RightFingers")
		b.left_fingers = fingers_read(bo, "LeftFingers")
		s.baked = b
	}
	return s, "", true
}
