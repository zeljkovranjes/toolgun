package weapon

import "core:fmt"
import "core:math"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:unicode"

@(private = "file")
unicode_letter_or_digit :: proc(c: rune) -> bool {
	return unicode.is_letter(c) || unicode.is_digit(c)
}

// Everything decided or changed for one weapon, saved beside the bake as
// <name>.weapon.json (the library's WeaponSetup, same JSON).
Weapon_Setup :: struct {
	version:                   int,
	name:                      string,
	source:                    string,
	source_hash:               string,
	output_folder:             string,
	type:                      Weapon_Type,
	type_manual:               bool,
	// The citizen holdtype; -1 is the type's default.
	hold_type:                 int,
	hold_type_manual:          bool,
	model_rotation:            Quat,
	scale:                     f32,
	orientation_manual:        bool,
	// toolgun's extension: the scale set by hand (--scale, --length, the
	// window's Size row), kept apart from orientation_manual, and what the
	// automatic size is measured against.
	scale_manual:              bool,
	scale_fit:                 Scale_Fit,
	reference_clip:            string,
	// The frame of reference_clip the weapon was read in (toolgun's addition
	// to the library's format; -1 when a setup does not say).
	reference_frame:           int,
	root_bone:                 string,
	attach_textures:           bool,
	texture_choices:           map[string]string,
	parts:                     [dynamic]Part_Setup,
	muzzle:                    Maybe(Point_Setup),
	eject:                     Maybe(Point_Setup),
	primary:                   Grip_Setup,
	support:                   Maybe(Grip_Setup),
	use_support_hand:          bool,
	index_on_trigger:          bool,
	weapon_animations:         map[Animation_Role]Animation_Binding,
	third_person:              map[Animation_Role]Character_Animation,
	stock_style:               Stock_Style,
	stock_style_manual:        bool,
	// toolgun's extension: the weapon's own third-person clips, those found
	// beside it, a list of the user's, or none (the stock ones).
	character_files_use:       Character_Files,
	character_files:           [dynamic]string,
	// toolgun's extension: what can be fitted to the gun.
	attachments:               [dynamic]Attachment,
	// toolgun's extension: what is heard and seen when it is used, what a
	// thrown one does, and its other looks.
	sounds:                    [Sound_Action]Sound_Choice,
	effects:                   [Effect_Kind]Effect,
	throw_kind:                Throw_Kind,
	throw_manual:              bool,
	skins:                     [dynamic]Skin,
	dual:                      bool,
	dual_manual:               bool,
	action_seconds:            map[Animation_Role]f32,
	action_seconds_key:        string,
	export_first_person:       bool,
	// toolgun's extension: the player's eye the viewmodel is placed for, in
	// the weapon's canonical space (inches; angles pitch, yaw, roll in
	// degrees) and the field of view it is framed for. Without eye_manual
	// the automatic pick (or the file's camera) is used and written here.
	eye_manual:                bool,
	eye_position:              Vec3,
	eye_angles:                Vec3,
	eye_fov:                   f32,
	// toolgun's extension: the stats set by hand (setup_stats has the rest).
	stats:                     Weapon_Stats,
	stats_set:                 bit_set[Weapon_Stat],
	// Its pictures in a game, and where the spawn menu lists it ("" follows
	// the type).
	thumbnail:                 Thumbnail,
	category:                  string,
	// The stock sequences in the project as it was read; not saved.
	stock_installed:           []string,
	arms_source:               string,
	take_splits:               map[string][dynamic]int,
	max_texture_size:          int,
	generated_hashes:          map[string]string,
	reload_touches_magazine:   bool,
	bake_corrected_animations: bool,
	use_corrected_animations:  bool,
	corrected_model:           string,
	corrected_clips:           map[Animation_Role]string,
	learned_grips:             [dynamic]Grip_Preset,
	contacts:                  map[Animation_Role]Contact_Track,
	events:                    [dynamic]Weapon_Event,
	ik:                        Ik_Settings,
	character:                 string,
	template:                  string,
	baked:                     Maybe(Baked_Grip),
}

SETUP_VERSION :: 1
NO_ARMS :: "none"

// What the automatic size is measured against: a typical real length for the
// weapon's type (the default), or that size grown or shrunk by how the
// target character's hands compare with the Human's, so a weapon looks held
// to scale by the Citizen's big hands.
Scale_Fit :: enum u8 {
	Real_World,
	Character,
}

setup_default :: proc(allocator := context.allocator) -> Weapon_Setup {
	context.allocator = allocator
	return {
		version = SETUP_VERSION,
		name = "weapon",
		type = .Custom,
		hold_type = -1,
		model_rotation = QUAT_IDENTITY,
		scale = 1,
		attach_textures = true,
		texture_choices = make(map[string]string),
		parts = make([dynamic]Part_Setup),
		primary = grip_setup_default(),
		use_support_hand = true,
		index_on_trigger = true,
		weapon_animations = make(map[Animation_Role]Animation_Binding),
		eye_fov = EYE_DEFAULT_FOV,
		third_person = make(map[Animation_Role]Character_Animation),
		action_seconds = make(map[Animation_Role]f32),
		export_first_person = true,
		thumbnail = THUMBNAIL_AUTO,
		take_splits = make(map[string][dynamic]int),
		max_texture_size = 2048,
		generated_hashes = make(map[string]string),
		bake_corrected_animations = true,
		corrected_clips = make(map[Animation_Role]string),
		learned_grips = make([dynamic]Grip_Preset),
		contacts = make(map[Animation_Role]Contact_Track),
		events = make([dynamic]Weapon_Event),
		ik = IK_DEFAULT,
		character = "human",
	}
}

// The placements made by hand moved with the weapon when its scale changes
// by ratio: they are in its canonical inches, which grow about its centre as
// the mesh does. Points on its bones (muzzle, eject) are in model units and
// follow by themselves; the automatic ones are found again.
setup_rescale :: proc(s: ^Weapon_Setup, ratio: f32) {
	if s.primary.manual {
		s.primary.contact *= ratio
	}
	if sup, has := &s.support.?; has && sup.manual {
		sup.contact *= ratio
	}
	if s.eye_manual {
		s.eye_position *= ratio
	}
	if e, has := &s.eject.?; has && e.manual {
		e.canonical *= ratio
	}
	s.ik.weapon_offset.pos *= ratio
	for &p in s.parts {
		if p.manual {
			p.center *= ratio
		}
	}
}

effective_hold_type :: proc(s: ^Weapon_Setup) -> int {
	return s.hold_type >= 0 ? s.hold_type : type_hold_type(s.type)
}

Part_Setup :: struct {
	kind:       Part_Kind,
	bone:       string,
	meshes:     [dynamic]string,
	confidence: f32,
	manual:     bool,
	center:     Vec3,
}

// A point with a direction on a weapon bone (bone-local, model units).
Point_Setup :: struct {
	bone:       string,
	position:   Vec3,
	rotation:   Quat,
	canonical:  Vec3,
	confidence: f32,
	manual:     bool,
}

Grip_Setup :: struct {
	style:      Grip_Style,
	contact:    Vec3,
	normal:     Vec3,
	axis:       Vec3,
	confidence: f32,
	reason:     string,
	manual:     bool,
	pose:       Maybe(Hand_Pose_Setup),
	// "" automatic, "Procedural", or a library grip's name.
	preset:     string,
	enabled:    bool,
}

grip_setup_default :: proc() -> Grip_Setup {
	return {style = .Wrap, normal = {0, 0, -1}, axis = {1, 0, 0}, enabled = true}
}

// A hand pose as the setup keeps it.
Hand_Pose_Setup :: struct {
	wrist_position:   Vec3,
	wrist_rotation:   Quat,
	flex:             [Finger_Kind][3]f32,
	flex_count:       [Finger_Kind]int,
	has:              bit_set[Finger_Kind],
	spread:           [Finger_Kind]f32,
	thumb_opposition: f32,
}

hand_pose_setup_from :: proc(p: Hand_Pose) -> Hand_Pose_Setup {
	return {p.wrist.pos, p.wrist.rot, p.flex, p.flex_count, p.has, p.spread, p.thumb_opposition}
}

hand_pose_setup_to_pose :: proc(s: Hand_Pose_Setup) -> Hand_Pose {
	return {wrist = {s.wrist_position, q_normalize(s.wrist_rotation)}, has = s.has, flex = s.flex, flex_count = s.flex_count, spread = s.spread, thumb_opposition = s.thumb_opposition}
}

Animation_Binding :: struct {
	clip:       string,
	variants:   [dynamic]string,
	confidence: f32,
	manual:     bool,
}

Character_Animation_Source :: enum u8 {
	Graph,
	Sequence,
	None,
}

Character_Animation :: struct {
	source:   Character_Animation_Source,
	model:    string,
	sequence: string,
	variants: [dynamic]string,
	manual:   bool,
}

character_animation_describe :: proc(c: Character_Animation) -> string {
	switch c.source {
	case .Graph: return "Character animgraph"
	case .Sequence: return c.sequence == "" ? "(no sequence)" : c.sequence
	case .None: return "None"
	}
	return "None"
}

Contact_State :: enum u8 {
	Locked,
	Released,
}

// A change of hand contact at a moment of an action (normalized time).
Contact_Key :: struct {
	hand:   Side,
	time:   f32,
	state:  Contact_State,
	// Seconds into the new state.
	blend:  f32,
	offset: Maybe([7]f32),
	// A weapon bone the hand follows while locked (the magazine in a reload).
	follow: string,
	target: string,
}

Contact_Track :: struct {
	keys:      [dynamic]Contact_Key,
	generated: bool,
	note:      string,
}

// A hand's contact weight (0 released, 1 locked) at normalized time t.
track_weight :: proc(track: ^Contact_Track, hand: Side, t, duration_seconds: f32) -> f32 {
	keys := make([dynamic]Contact_Key, context.temp_allocator)
	for k in track.keys {
		if k.hand == hand {
			append(&keys, k)
		}
	}
	slice.stable_sort_by(keys[:], proc(a, b: Contact_Key) -> bool {return a.time < b.time})
	weight: f32 = 1
	for k in keys {
		if k.time > t {
			break
		}
		target: f32 = k.state == .Locked ? 1 : 0
		blend_norm: f32 = duration_seconds > 1e-3 ? k.blend / duration_seconds : 0
		u: f32 = blend_norm <= 1e-5 ? 1 : clamp((t - k.time) / blend_norm, 0, 1)
		u = u * u * (3 - 2 * u)
		weight += (target - weight) * u
	}
	return clamp(weight, 0, 1)
}

Ik_Settings :: struct {
	wrist_preference: f32,
	weapon_offset:    XForm,
	smoothing:        f32,
	reach_slack:      f32,
}

IK_DEFAULT :: Ik_Settings{0.35, XFORM_IDENTITY, 0.35, 1.5}

Stock_Style :: enum u8 {
	None,
	Melee1H,
	Melee2H,
	Polearm,
	MeleeDual,
	Fists,
	DualPistols,
	Throwable,
	Drink,
	Inject,
	Eat,
	Pills,
	Bandage,
	Device,
	Carry,
	CarryTwoHanded,
	Shoulder,
}

Weapon_Event_Kind :: enum u8 {
	Fire,
	MuzzleFlash,
	ShellEject,
	MagazineDetach,
	MagazineInsert,
	BoltPull,
	BoltRelease,
	ReloadComplete,
}

Weapon_Event :: struct {
	role:   Animation_Role,
	kind:   Weapon_Event_Kind,
	time:   f32,
	manual: bool,
}

event_engine_name :: proc(k: Weapon_Event_Kind) -> string {
	switch k {
	case .Fire: return "weapon_fire"
	case .MuzzleFlash: return "muzzle_flash"
	case .ShellEject: return "shell_eject"
	case .MagazineDetach: return "magazine_detach"
	case .MagazineInsert: return "magazine_insert"
	case .BoltPull: return "bolt_pull"
	case .BoltRelease: return "bolt_release"
	case .ReloadComplete: return "reload_complete"
	}
	return ""
}

event_label :: proc(k: Weapon_Event_Kind) -> string {
	switch k {
	case .Fire: return "Fire"
	case .MuzzleFlash: return "Muzzle flash"
	case .ShellEject: return "Shell eject"
	case .MagazineDetach: return "Magazine detach"
	case .MagazineInsert: return "Magazine insert"
	case .BoltPull: return "Bolt pull"
	case .BoltRelease: return "Bolt release"
	case .ReloadComplete: return "Reload complete"
	}
	return ""
}

// The solved grip in the form the bake consumes.
Baked_Grip :: struct {
	character:          string,
	hold_bone:          string,
	weapon_in_hold:     XForm,
	right_hand:         XForm,
	left_hand:          Maybe(XForm),
	right_fingers:      [dynamic]Finger_Rotation,
	left_fingers:       [dynamic]Finger_Rotation,
	right_elbow:        Maybe(Vec3),
	left_elbow:         Maybe(Vec3),
	quality:            string,
	second_weapon_bone: string,
	second_hold_bone:   string,
	second_in_hold:     Maybe(XForm),
}

Finger_Rotation :: struct {
	bone:     string,
	rotation: Quat,
}

POSE_NOISE :: f32(1e-3)
ELBOW_NOISE :: f32(0.5)

@(private = "file")
keep_xf :: proc(next, prev: XForm, tol: f32) -> XForm {
	a := [7]f32{next.pos.x, next.pos.y, next.pos.z, next.rot.x, next.rot.y, next.rot.z, next.rot.w}
	b := [7]f32{prev.pos.x, prev.pos.y, prev.pos.z, prev.rot.x, prev.rot.y, prev.rot.z, prev.rot.w}
	for i in 0 ..< 7 {
		if abs(a[i] - b[i]) > tol {
			return next
		}
	}
	return prev
}

@(private = "file")
keep_v3 :: proc(next, prev: Vec3, tol: f32) -> Vec3 {
	for i in 0 ..< 3 {
		if abs(next[i] - prev[i]) > tol {
			return next
		}
	}
	return prev
}

@(private = "file")
keep_q :: proc(next, prev: Quat, tol: f32) -> Quat {
	if abs(next.x - prev.x) > tol || abs(next.y - prev.y) > tol || abs(next.z - prev.z) > tol || abs(next.w - prev.w) > tol {
		return next
	}
	return prev
}

// Values that moved less than sampling noise keep their previous value, so
// re-baking an unchanged weapon writes identical files (BakedGrip.SettledOn).
baked_settled_on :: proc(b: ^Baked_Grip, previous: Maybe(Baked_Grip)) {
	prev, ok := previous.?
	if !ok || prev.character != b.character || prev.hold_bone != b.hold_bone {
		return
	}
	same_right := false
	b.weapon_in_hold = keep_xf(b.weapon_in_hold, prev.weapon_in_hold, POSE_NOISE)
	r := keep_xf(b.right_hand, prev.right_hand, POSE_NOISE)
	same_right = r == prev.right_hand
	b.right_hand = r
	same_left := false
	if l, has := b.left_hand.?; has {
		if pl, had := prev.left_hand.?; had {
			k := keep_xf(l, pl, POSE_NOISE)
			same_left = k == pl
			b.left_hand = k
		}
	} else {
		same_left = prev.left_hand == nil
	}
	if e, has := b.right_elbow.?; has {
		if pe, had := prev.right_elbow.?; had {
			b.right_elbow = keep_v3(e, pe, ELBOW_NOISE)
		}
	}
	if e, has := b.left_elbow.?; has {
		if pe, had := prev.left_elbow.?; had {
			b.left_elbow = keep_v3(e, pe, ELBOW_NOISE)
		}
	}
	if s, has := b.second_in_hold.?; has {
		if ps, had := prev.second_in_hold.?; had {
			b.second_in_hold = keep_xf(s, ps, POSE_NOISE)
		}
	}
	for &f in b.right_fingers {
		for p in prev.right_fingers {
			if p.bone == f.bone {
				f.rotation = keep_q(f.rotation, p.rotation, POSE_NOISE)
			}
		}
	}
	for &f in b.left_fingers {
		for p in prev.left_fingers {
			if p.bone == f.bone {
				f.rotation = keep_q(f.rotation, p.rotation, POSE_NOISE)
			}
		}
	}
	if same_right && same_left {
		b.quality = prev.quality
	}
}

// ---- auto setup ----

// Turns an analysis into a complete setup, keeping what the user marked
// manual in previous (AutoSetup.Build).
auto_setup :: proc(a: ^Weapon_Analysis, previous: Maybe(Weapon_Setup), stock: []string = nil, allocator := context.allocator) -> Weapon_Setup {
	context.allocator = allocator
	s, ok := previous.?
	if !ok {
		s = setup_default()
	}
	if s.name == "" || s.name == "weapon" {
		s.name = a.asset.name
	}
	if s.source == "" {
		s.source = a.asset.source_path
	}
	if !s.type_manual {
		s.type = a.type.type
	}
	if !s.throw_manual {
		s.throw_kind = throw_kind_of(stock_name_of(&a.asset), a.type.type)
	}
	if !s.orientation_manual {
		s.model_rotation = a.model_to_canonical
	}
	// The analysis was read at the setup's scale when it was set by hand.
	s.scale = a.scale
	s.reference_clip = a.reference_clip
	s.reference_frame = a.reference_frame
	s.root_bone = a.asset.skeleton.bones[a.root_bone].name
	parts := make([dynamic]Part_Setup)
	for p in s.parts {
		if p.manual {
			append(&parts, p)
		}
	}
	manual_count := len(parts)
	for p in a.parts {
		taken := false
		for m in parts[:manual_count] {
			if m.kind == p.kind {
				taken = true
			}
		}
		if taken {
			continue
		}
		meshes := make([dynamic]string)
		append(&meshes, ..p.meshes)
		append(&parts, Part_Setup{kind = p.kind, bone = p.bone, meshes = meshes, confidence = p.confidence, center = p.center})
	}
	s.parts = parts
	if m, has := s.muzzle.?; !has || !m.manual {
		s.muzzle = nil
		if d, det := a.muzzle.?; det {
			s.muzzle = point_setup(a, d)
		}
	}
	if e, has := s.eject.?; !has || !e.manual {
		s.eject = nil
		if d, det := a.eject.?; det && is_firearm(s.type) && s.type != .Revolver && s.type != .Launcher {
			s.eject = point_setup(a, d)
		}
	}
	if !s.primary.manual {
		if p, has := primary_grip(a, &s).?; has {
			s.primary = grip_setup_of(p)
		}
	}
	if sup, has := s.support.?; !has || !sup.manual {
		s.support = nil
		if d, det := a.support.?; det {
			s.support = grip_setup_of(d)
		}
	}
	if !s.dual_manual {
		s.dual = analysis_dual(a)
	}
	s.use_support_hand = s.support != nil && (type_two_handed(s.type) || s.type == .Melee && !one_hand_named(stock_name_of(&a.asset))) && !s.dual
	for role in ROLES_ALL {
		if existing, has := s.weapon_animations[role]; has && existing.manual {
			continue
		}
		if g, has := a.assigned[role]; has {
			variants := make([dynamic]string)
			if more, has_more := a.variants[role]; has_more {
				append(&variants, ..more[:])
			}
			s.weapon_animations[role] = {clip = g.animation, confidence = g.confidence, variants = variants}
		} else {
			delete_key(&s.weapon_animations, role)
		}
	}
	for role in ROLES_ALL {
		if tp, has := s.third_person[role]; !has || !tp.manual {
			s.third_person[role] = {source = .Graph, variants = make([dynamic]string)}
		}
	}
	if !s.stock_style_manual {
		s.stock_style = stock_suggest(s.type, stock_name_of(&a.asset), analysis_length(a), s.use_support_hand && s.support != nil, s.dual)
	}
	if len(stock) > 0 {
		stock_apply(&s, s.stock_style, stock)
		s.stock_installed = slice.clone(stock)
	}
	default_contacts(&s, a)
	detect_events(&s, a)
	return s
}

point_setup :: proc(a: ^Weapon_Analysis, p: Point_Detection) -> Point_Setup {
	sc := a.scale > 1e-6 ? a.scale : 1
	return {bone = p.bone, position = p.local.pos / sc, rotation = p.local.rot, canonical = p.model.pos, confidence = p.confidence, manual = p.manual}
}

grip_setup_of :: proc(g: Grip_Candidate) -> Grip_Setup {
	return {style = g.style, contact = g.surface.contact, normal = g.surface.normal, axis = g.surface.axis, confidence = g.confidence, reason = g.reason, manual = g.manual, enabled = true}
}

// A stored grip re-measured on the geometry (AutoSetup.Candidate).
grip_candidate_of :: proc(a: ^Weapon_Analysis, g: Grip_Setup) -> (Grip_Candidate, bool) {
	if !g.enabled {
		return {}, false
	}
	surface, ok := surface_from_point(weapon_bvh(a), g.contact + g.normal * 0.05, g.axis)
	if !ok {
		return {}, false
	}
	if length_sq(g.normal) > 0.5 {
		surface.normal = normalize(g.normal)
	}
	if length_sq(g.axis) > 0.5 {
		n := surface.normal
		projected := g.axis - n * dot(g.axis, n)
		if length_sq(projected) > 1e-4 {
			surface.axis = normalize(projected)
		}
	}
	return {surface = surface, style = g.style, confidence = g.confidence, reason = g.reason, manual = g.manual}, true
}

@(private = "file")
set_track :: proc(s: ^Weapon_Setup, role: Animation_Role, keys: ..Contact_Key) {
	if existing, ok := s.contacts[role]; ok && len(existing.keys) > 0 && !existing.generated {
		return
	}
	k := make([dynamic]Contact_Key)
	append(&k, ..keys)
	s.contacts[role] = {keys = k, generated = true}
}

// The support hand stays on through idle and fire, lets go for reloads and
// melee, and follows the pump it works (AutoSetup.DefaultContacts).
default_contacts :: proc(s: ^Weapon_Setup, a: ^Weapon_Analysis) {
	if !s.use_support_hand {
		return
	}
	pistol := s.type == .Pistol || s.type == .Revolver
	release: f32 = pistol ? 0.12 : 0.18
	ret: f32 = pistol ? 0.82 : 0.86
	for role in ([]Animation_Role{.Reload, .Tactical_Reload, .Empty_Reload}) {
		set_track(s, role, Contact_Key{hand = .Left, time = release, state = .Released, blend = 0.3}, Contact_Key{hand = .Left, time = ret, state = .Locked, blend = 0.3})
	}
	set_track(s, .Reload_Start, Contact_Key{hand = .Left, time = 0.15, state = .Released, blend = 0.25})
	set_track(s, .Reload_Insert, Contact_Key{hand = .Left, time = 0, state = .Released, blend = 0})
	set_track(s, .Reload_End, Contact_Key{hand = .Left, time = 0, state = .Released, blend = 0}, Contact_Key{hand = .Left, time = 0.7, state = .Locked, blend = 0.25})
	set_track(s, .Melee, Contact_Key{hand = .Left, time = 0.05, state = .Released, blend = 0.1}, Contact_Key{hand = .Left, time = 0.85, state = .Locked, blend = 0.2})
	set_track(s, .Sprint, Contact_Key{hand = .Left, time = 0, state = .Released, blend = 0.2})
	set_track(s, .Holster, Contact_Key{hand = .Left, time = 0, state = .Released, blend = 0.15})
	set_track(s, .Draw, Contact_Key{hand = .Left, time = 0, state = .Released, blend = 0}, Contact_Key{hand = .Left, time = 0.7, state = .Locked, blend = 0.2})
	if s.type == .Shotgun {
		if pump := analysis_part(a, .Pump); pump != nil && pump.bone != "" {
			set_track(s, .Bolt, Contact_Key{hand = .Left, time = 0, state = .Locked, blend = 0, follow = pump.bone})
		}
	}
}

@(private = "file")
part_bone_index :: proc(a: ^Weapon_Analysis, kind: Part_Kind) -> (int, bool) {
	p := analysis_part(a, kind)
	if p == nil || p.bone == "" {
		return -1, false
	}
	i := index_of(a.asset.skeleton, p.bone)
	return i, i >= 0
}

@(private = "file")
role_clip :: proc(a: ^Weapon_Analysis, s: ^Weapon_Setup, role: Animation_Role) -> ^Clip {
	if b, ok := s.weapon_animations[role]; ok {
		return find_clip(&a.asset, b.clip)
	}
	return nil
}

// Normalized times a bone first leaves rest by threshold of its peak travel,
// and settles back (AutoSetup.LeaveAndReturn).
leave_and_return :: proc(clip: ^Clip, bone: int, threshold: f32) -> (leave: Maybe(f32), back: Maybe(f32)) {
	n := frame_count(clip^)
	if n < 3 {
		return
	}
	rest := clip.frames[bone].pos
	travel := make([]f32, n, context.temp_allocator)
	peak: f32
	for f in 0 ..< n {
		travel[f] = distance(clip.frames[f * clip.bones + bone].pos, rest)
		peak = max(peak, travel[f])
	}
	if peak < 0.05 {
		return
	}
	limit := peak * threshold
	first, last := -1, -1
	for d, f in travel {
		if d > limit {
			if first < 0 {
				first = f
			}
			last = f
		}
	}
	norm :: proc(f, n: int) -> f32 {return f32(f) / f32(n - 1)}
	if first >= 0 {
		leave = norm(first, n)
	}
	if last >= 0 && last < n - 1 {
		back = norm(last + 1, n)
	}
	return
}

@(private = "file")
peak_travel :: proc(clip: ^Clip, bone: int) -> f32 {
	n := frame_count(clip^)
	if n < 2 {
		return 0
	}
	rest := clip.frames[bone].pos
	best := 0
	m: f32
	for f in 0 ..< n {
		d := distance(clip.frames[f * clip.bones + bone].pos, rest)
		if d > m {
			m = d
			best = f
		}
	}
	return f32(best) / f32(n - 1)
}

// Events from part motion (AutoSetup.DetectEvents).
detect_events :: proc(s: ^Weapon_Setup, a: ^Weapon_Analysis) {
	kept := make([dynamic]Weapon_Event)
	for e in s.events {
		if e.manual {
			append(&kept, e)
		}
	}
	s.events = kept
	add :: proc(s: ^Weapon_Setup, role: Animation_Role, kind: Weapon_Event_Kind, time: f32) {
		for e in s.events {
			if e.role == role && e.kind == kind {
				return
			}
		}
		append(&s.events, Weapon_Event{role, kind, clamp01(time), false})
	}
	if is_firearm(s.type) {
		for role in ([]Animation_Role{.Fire, .Ads_Fire, .Fire_Empty}) {
			if !(role in s.weapon_animations) {
				continue
			}
			add(s, role, .Fire, 0)
			add(s, role, .MuzzleFlash, 0)
			if s.eject != nil {
				bolt, has_bolt := part_bone_index(a, .Slide)
				if !has_bolt {
					bolt, has_bolt = part_bone_index(a, .Bolt)
				}
				clip := role_clip(a, s, role)
				peak: f32 = 0.15
				if has_bolt && clip != nil {
					peak = peak_travel(clip, bolt)
				}
				add(s, role, .ShellEject, peak)
			}
		}
	}
	for role in ([]Animation_Role{.Reload, .Tactical_Reload, .Empty_Reload}) {
		clip := role_clip(a, s, role)
		if clip == nil {
			continue
		}
		if mag, ok := part_bone_index(a, .Magazine); ok {
			l, r := leave_and_return(clip, mag, 0.35)
			if v, has := l.?; has {add(s, role, .MagazineDetach, v)}
			if v, has := r.?; has {add(s, role, .MagazineInsert, v)}
		}
		if role == .Empty_Reload || role == .Reload {
			bolt, ok := part_bone_index(a, .Bolt)
			if !ok {bolt, ok = part_bone_index(a, .Charging_Handle)}
			if !ok {bolt, ok = part_bone_index(a, .Slide)}
			if ok {
				p, r := leave_and_return(clip, bolt, 0.25)
				if v, has := p.?; has {add(s, role, .BoltPull, v)}
				if v, has := r.?; has {add(s, role, .BoltRelease, v)}
			}
		}
		add(s, role, .ReloadComplete, 0.95)
	}
	if bc := role_clip(a, s, .Bolt); bc != nil {
		bb, ok := part_bone_index(a, .Bolt)
		if !ok {bb, ok = part_bone_index(a, .Pump)}
		if !ok {bb, ok = part_bone_index(a, .Charging_Handle)}
		if ok {
			p, r := leave_and_return(bc, bb, 0.25)
			if v, has := p.?; has {add(s, .Bolt, .BoltPull, v)}
			if v, has := r.?; has {add(s, .Bolt, .BoltRelease, v)}
		}
	}
}

// ---- action timing ----

RELOAD_ROLES := [3]Animation_Role{.Reload, .Tactical_Reload, .Empty_Reload}

overlay_decides :: proc(s: ^Weapon_Setup, role: Animation_Role) -> bool {
	tp, ok := s.third_person[role]
	return ok && tp.source == .Sequence && tp.sequence != ""
}

// How long an action lasts in game (ActionTiming.Seconds).
action_seconds :: proc(s: ^Weapon_Setup, asset: ^Weapon_Asset, role: Animation_Role) -> f32 {
	if role_graph_trigger(role) != "" && !role_is_shell_reload(role) && !overlay_decides(s, role) {
		if measured, ok := s.action_seconds[role]; ok && measured > 0.05 {
			return measured
		}
	}
	if b, ok := s.weapon_animations[role]; ok && asset != nil {
		if c := find_clip(asset, b.clip); c != nil && duration(c^) > 0.01 {
			return max(duration(c^), 0.05)
		}
	}
	return default_seconds(role)
}

baked_seconds :: proc(s: ^Weapon_Setup, asset: ^Weapon_Asset, role: Animation_Role) -> f32 {
	has_clip := false
	if b, ok := s.weapon_animations[role]; ok && asset != nil {
		if c := find_clip(asset, b.clip); c != nil && duration(c^) > 0.01 {
			has_clip = true
		}
	}
	return overlay_decides(s, role) && !has_clip ? 0 : action_seconds(s, asset, role)
}

default_seconds :: proc(role: Animation_Role) -> f32 {
	#partial switch role {
	case .Fire, .Ads_Fire, .Fire_Empty: return 0.25
	case .Reload, .Tactical_Reload, .Empty_Reload: return 2.2
	case .Draw: return 0.8
	case .Holster: return 0.6
	case .Melee: return 0.8
	case .Bolt: return 0.9
	case .Reload_Start, .Reload_End: return 0.6
	case .Reload_Insert: return 0.5
	}
	return 1
}

// ---- support-hand planning over actions ----

Contact_Sample :: struct {
	time:  f32,
	wrist: XForm,
}

Contact_Plan :: struct {
	keys:     [dynamic]Contact_Key,
	touches:  [dynamic][2]f32,
	closest:  f32,
	note:     string,
}

TOUCH_RADIUS :: f32(8)
TOUCH_BAND :: f32(2.5)
SPEED_WEIGHT :: f32(0.05)
MAGAZINE_WEIGHT :: f32(0.15)
LEAVE_DISTANCE :: f32(2.5)
HOME_RADIUS :: f32(6)
SECOND_TOUCH_MAX_SHIFT :: f32(10)
SECOND_TOUCH_SLACK :: f32(4)
CORRECTION_SPEED :: f32(30)
RELEASE_BLEND :: f32(0.18)
TOUCH_BLEND :: f32(0.16)
RETURN_BLEND :: f32(0.28)

blend_for :: proc "contextless" (shift: f32) -> f32 {
	return clamp(0.12 + shift / CORRECTION_SPEED, TOUCH_BLEND, 0.6)
}

offset_from :: proc "contextless" (grip, target: XForm) -> [7]f32 {
	rot := q_normalize(q_mul(target.rot, conj(grip.rot)))
	pos := target.pos - grip.pos
	return {pos.x, pos.y, pos.z, rot.x, rot.y, rot.z, rot.w}
}

apply_offset :: proc "contextless" (grip: XForm, offset: Maybe([7]f32)) -> XForm {
	o, ok := offset.?
	if !ok {
		return grip
	}
	rot := q_normalize(quat(o[3], o[4], o[5], o[6]))
	return {grip.pos + {o[0], o[1], o[2]}, q_normalize(q_mul(rot, grip.rot))}
}

@(private = "file")
plan_fallback :: proc(why: string, c: f32, release, ret: f32) -> Contact_Plan {
	keys := make([dynamic]Contact_Key)
	append(&keys, Contact_Key{hand = .Left, time = release, state = .Released, blend = 0.3}, Contact_Key{hand = .Left, time = ret, state = .Locked, blend = 0.3, target = "grip"})
	return {keys, make([dynamic][2]f32), c, why}
}

// Reload: grip, released as the animation leaves, locked on the magazine
// while the animated hand is there (up to two touches), back on the grip
// (ContactPlanner.PlanReload).
plan_reload :: proc(samples: []Contact_Sample, grip, magazine: XForm, seconds_in: f32, weapon: Maybe(Bounds), fallback_release: f32 = 0.18, fallback_return: f32 = 0.86) -> Contact_Plan {
	seconds := max(0.2, seconds_in)
	offset := offset_from(grip, magazine)
	if len(samples) < 4 {
		return plan_fallback("no samples of the character's reload", math.nan_f32(), fallback_release, fallback_return)
	}
	n := len(samples)
	dt := seconds / max(1, f32(n - 1))
	d := make([]f32, n, context.temp_allocator)
	far := 0
	far_d := -F32_MAX
	for i in 0 ..< n {
		dd := distance(samples[i].wrist.pos, samples[0].wrist.pos)
		if dd > far_d {
			far_d = dd
			far = i
		}
	}
	for i in 0 ..< n {
		p := samples[i].wrist.pos
		away := i <= far ? distance(p, samples[0].wrist.pos) >= LEAVE_DISTANCE : distance(p, samples[n - 1].wrist.pos) >= HOME_RADIUS
		to_mag := distance(p, magazine.pos)
		to_weapon := to_mag
		if b, ok := weapon.?; ok {
			to_weapon = math.sqrt(b_dist_sq(b, p))
		}
		speed := distance(samples[min(i + 1, n - 1)].wrist.pos, samples[max(i - 1, 0)].wrist.pos) / (2 * dt)
		d[i] = away && to_weapon <= TOUCH_RADIUS ? to_weapon + speed * SPEED_WEIGHT + to_mag * MAGAZINE_WEIGHT : F32_MAX
	}
	if slice.min(d) == F32_MAX {
		return plan_fallback("the reload never brings the hand to the weapon", math.nan_f32(), fallback_release, fallback_return)
	}
	Window :: struct {
		a, b: int,
	}
	touches := make([dynamic]Window, context.temp_allocator)
	used := make([]bool, n, context.temp_allocator)
	order := make([]int, n, context.temp_allocator)
	for i in 0 ..< n {
		order[i] = i
	}
	Ctx :: struct {
		d: []f32,
	}
	ctx := Ctx{d}
	context.user_ptr = &ctx
	slice.stable_sort_by(order, proc(x, y: int) -> bool {
		c := (^Ctx)(context.user_ptr)
		return c.d[x] < c.d[y]
	})
	for i in order {
		if used[i] || d[i] == F32_MAX || len(touches) >= 2 {
			continue
		}
		limit := d[i] + TOUCH_BAND
		a, b := i, i
		for a > 0 && !used[a - 1] && d[a - 1] <= limit {a -= 1}
		for b < n - 1 && !used[b + 1] && d[b + 1] <= limit {b += 1}
		for k in a ..= b {used[k] = true}
		for k in max(0, a - 2) ..= min(n - 1, b + 2) {used[k] = true}
		append(&touches, Window{a, b})
	}
	shift :: proc(samples: []Contact_Sample, w: Window, mag: Vec3) -> f32 {
		m := F32_MAX
		for i in w.a ..= w.b {
			m = min(m, distance(samples[i].wrist.pos, mag))
		}
		return m
	}
	primary := touches[0]
	primary_shift := shift(samples, primary, magazine.pos)
	for w in touches {
		s := shift(samples, w, magazine.pos)
		if s < primary_shift {
			primary = w
			primary_shift = s
		}
	}
	kept := make([dynamic]Window, context.temp_allocator)
	for w in touches {
		if w == primary || shift(samples, w, magazine.pos) <= min(SECOND_TOUCH_MAX_SHIFT, primary_shift + SECOND_TOUCH_SLACK) {
			append(&kept, w)
		}
	}
	slice.sort_by(kept[:], proc(x, y: Window) -> bool {return x.a < y.a})
	start := samples[0].wrist.pos
	end := samples[n - 1].wrist.pos
	first_touch := samples[kept[0].a].time
	last_touch := samples[kept[len(kept) - 1].b].time
	N :: proc(s, seconds: f32) -> f32 {return s / seconds}
	leave: f32
	for s in samples {
		if s.time < first_touch && distance(s.wrist.pos, start) > LEAVE_DISTANCE {
			leave = s.time
			break
		}
	}
	if leave <= 0 {
		leave = max(0.02, first_touch - N(RELEASE_BLEND + TOUCH_BLEND, seconds) - 0.05)
	}
	back: f32
	for s in samples {
		if s.time > last_touch && distance(s.wrist.pos, end) < LEAVE_DISTANCE {
			back = s.time
			break
		}
	}
	if back <= 0 {
		back = min(0.95, max(last_touch + 0.05, fallback_return))
	}
	keys := make([dynamic]Contact_Key)
	cursor: f32
	add :: proc(keys: ^[dynamic]Contact_Key, cursor: ^f32, t_in: f32, state: Contact_State, blend: f32, off: Maybe([7]f32), target: string, seconds: f32) {
		t := clamp(max(t_in, cursor^), 0, 0.98)
		append(keys, Contact_Key{hand = .Left, time = t, state = state, blend = blend, offset = off, target = target})
		cursor^ = t + blend / seconds + 0.005
	}
	add(&keys, &cursor, leave - N(RELEASE_BLEND, seconds) * 0.5, .Released, RELEASE_BLEND, nil, "", seconds)
	touch_list := make([dynamic][2]f32)
	for w in kept {
		ta := samples[w.a].time
		tb := samples[w.b].time
		blend := blend_for(shift(samples, w, magazine.pos))
		add(&keys, &cursor, ta - N(blend, seconds), .Locked, blend, offset, "magazine", seconds)
		locked_at := keys[len(keys) - 1].time + N(blend, seconds)
		add(&keys, &cursor, max(tb, locked_at), .Released, blend, nil, "", seconds)
		append(&touch_list, [2]f32{locked_at, keys[len(keys) - 1].time})
	}
	add(&keys, &cursor, back - N(RETURN_BLEND, seconds), .Locked, RETURN_BLEND, nil, "grip", seconds)
	sh: f32
	for w in kept {
		sh = max(sh, shift(samples, w, magazine.pos))
	}
	note := fmt.aprintf("%d magazine touch%s, hand moved up to %.1f in onto this magazine", len(kept), len(kept) == 1 ? "" : "es", sh)
	return {keys, touch_list, sh, note}
}

// Reload without magazine contact: the hand lets go as the animation takes
// it off and returns with it (ContactPlanner.PlanRelease).
plan_release :: proc(samples: []Contact_Sample, seconds_in: f32, fallback_release: f32 = 0.18, fallback_return: f32 = 0.86) -> Contact_Plan {
	seconds := max(0.2, seconds_in)
	release := fallback_release
	back := fallback_return
	n := len(samples)
	if n >= 4 {
		start := samples[0].wrist.pos
		end := samples[n - 1].wrist.pos
		far := 0
		far_d := -F32_MAX
		for s, i in samples {
			dd := distance(s.wrist.pos, start)
			if dd > far_d {
				far_d = dd
				far = i
			}
		}
		if distance(samples[far].wrist.pos, start) > LEAVE_DISTANCE * 2 {
			leave_time: f32
			for s in samples {
				if distance(s.wrist.pos, start) > LEAVE_DISTANCE {
					leave_time = s.time
					break
				}
			}
			release = max(0, leave_time - RELEASE_BLEND / seconds * 0.5)
			home_time: f32
			for s in samples[far:] {
				if distance(s.wrist.pos, end) < LEAVE_DISTANCE {
					home_time = s.time
					break
				}
			}
			back = home_time > 0 ? max(release + RELEASE_BLEND / seconds + 0.01, home_time - RETURN_BLEND / seconds) : fallback_return
		}
	}
	keys := make([dynamic]Contact_Key)
	append(&keys, Contact_Key{hand = .Left, time = release, state = .Released, blend = RELEASE_BLEND}, Contact_Key{hand = .Left, time = clamp(back, 0, 0.98), state = .Locked, blend = RETURN_BLEND, target = "grip"})
	return {keys, make([dynamic][2]f32), 0, "the hand follows the character's reload"}
}

// A character action sampled over its normalized time.
Action_Track :: struct {
	role:    Animation_Role,
	seconds: f32,
	times:   []f32,
	poses:   []Character_Pose,
}

Action_Contact_Plan :: struct {
	magazine:        Maybe(Hand_Pose),
	magazine_region: Maybe(Grip_Region),
	plans:           map[Animation_Role]Contact_Plan,
}

// Plans the support hand over the character's actions (ActionContacts.Plan).
plan_action_contacts :: proc(weapon: ^Weapon_Analysis, setup: ^Weapon_Setup, character: ^Character_Rig, grip: ^Grip_Solution, tracks: []Action_Track, options: Grip_Options = GRIP_OPTIONS_DEFAULT) -> Action_Contact_Plan {
	plan := Action_Contact_Plan{plans = make(map[Animation_Role]Contact_Plan)}
	left, has_left := grip.left.?
	if !has_left || !character.has_left || !setup.use_support_hand {
		return plan
	}
	region, has_region := magazine_region(weapon)
	if has_region {
		plan.magazine_region = region
	}
	samples_of :: proc(track: ^Action_Track, character: ^Character_Rig, grip: ^Grip_Solution) -> []Contact_Sample {
		out := make([]Contact_Sample, len(track.poses), context.temp_allocator)
		for &p, i in track.poses {
			w := pose_world_of(&p)
			weapon_world := compose(w[character.hold_bone], grip.weapon_in_hold)
			out[i] = {track.times[i], to_local(weapon_world, w[character.left.hand])}
		}
		return out
	}
	reloads := make([dynamic]^Action_Track, context.temp_allocator)
	for &t in tracks {
		if slice.contains(RELOAD_ROLES[:], t.role) {
			append(&reloads, &t)
		}
	}
	if !setup.reload_touches_magazine {
		for t in reloads {
			plan.plans[t.role] = plan_release(samples_of(t, character, grip), t.seconds)
		}
		return plan
	}
	if has_region {
		if surface, has_surface := region.surface.?; has_surface && len(reloads) > 0 {
			first := samples_of(reloads[0], character, grip)
			nearest := first[0]
			best := F32_MAX
			for s in first {
				dd := distance(s.wrist.pos, surface.contact)
				if dd < best {
					best = dd
					nearest = s
				}
			}
			if m, ok := solve_on_region(weapon, &region, character, grip, nearest.wrist, options); ok {
				plan.magazine = m
			}
		}
	}
	for t in reloads {
		mag, ok := plan.magazine.?
		if !ok {
			break
		}
		plan.plans[t.role] = plan_reload(samples_of(t, character, grip), left.wrist, mag.wrist, t.seconds, weapon.weapon_bounds)
	}
	return plan
}

// The planned tracks written into the setup, user-edited ones left alone.
apply_action_contacts :: proc(setup: ^Weapon_Setup, plan: ^Action_Contact_Plan) {
	for role, p in plan.plans {
		if existing, ok := setup.contacts[role]; ok && len(existing.keys) > 0 && !existing.generated {
			continue
		}
		setup.contacts[role] = {keys = p.keys, generated = true, note = p.note}
	}
}

// ---- stock third-person animations ----

STOCK_MODEL :: "weapon_importer/stock/wi_stock_third_person.vmdl"

stock_label :: proc(s: Stock_Style) -> string {
	switch s {
	case .None: return "Character animgraph"
	case .Melee1H: return "One-handed melee"
	case .Melee2H: return "Two-handed melee"
	case .Polearm: return "Polearm"
	case .MeleeDual: return "Dual melee"
	case .Fists: return "Fists"
	case .DualPistols: return "Dual pistols"
	case .Throwable: return "Throwable"
	case .Drink: return "Drink"
	case .Inject: return "Injection"
	case .Eat: return "Eat"
	case .Pills: return "Pills"
	case .Bandage: return "Bandage"
	case .Device: return "Device"
	case .Carry: return "Carry (one hand)"
	case .CarryTwoHanded: return "Carry (two hands)"
	case .Shoulder: return "On the shoulder"
	}
	return ""
}

stock_style_name :: proc(s: Stock_Style) -> string {
	return fmt.tprint(s)
}

@(private = "file") POLEARM_NAMES := []string{"spear", "halberd", "pike", "staff", "glaive", "lance", "naginata", "polearm", "trident", "scythe", "quarterstaff", "bo"}
// Swung in one hand, however long the handle is.
@(private = "file") ONE_HAND_NAMES := []string{"crowbar", "machete", "knife", "dagger", "hatchet", "tomahawk", "cleaver", "wrench", "baton", "nightstick", "truncheon", "sickle", "rapier", "sabre", "saber", "cutlass", "wakizashi", "tanto", "onehanded", "1h"}
@(private = "file") THROW_NAMES := []string{"grenade", "molotov", "flashbang", "frag", "throwable", "smoke", "stun", "cocktail", "dynamite"}
@(private = "file") INJECT_NAMES := []string{"syringe", "injector", "adrenaline", "stim", "stimpack", "needle", "epipen", "morphine", "shot"}
@(private = "file") DRINK_NAMES := []string{"bottle", "flask", "potion", "drink", "soda", "beer", "water", "canteen", "bleach", "juice", "vodka", "whiskey", "wine", "cola", "can", "mug", "cup"}
@(private = "file") EAT_NAMES := []string{"food", "apple", "bread", "burger", "sandwich", "snack", "meat", "fruit", "ration", "candy", "chocolate", "banana", "eat"}
@(private = "file") PILL_NAMES := []string{"pill", "pills", "tablets", "medication", "painkiller", "painkillers", "capsule", "capsules"}
@(private = "file") BANDAGE_NAMES := []string{"bandage", "gauze", "medkit", "firstaid", "splint", "tourniquet"}
@(private = "file") DEVICE_NAMES := []string{"phone", "cellphone", "smartphone", "radio", "walkie", "detonator", "remote", "gps", "scanner", "pda", "tablet", "detector", "device"}

// The stock style for a weapon (StockThirdPerson.Suggest).
stock_suggest :: proc(t: Weapon_Type, name: string, length_in: f32, two_handed, dual: bool) -> Stock_Style {
	tokens := split_tokens(name)
	joined := joined_tokens(tokens)
	named :: proc(tokens: []string, joined: string, words: []string) -> bool {
		if has_token(tokens, ..words) {
			return true
		}
		for w in words {
			if len(w) >= 6 && strings.contains(joined, w) {
				return true
			}
		}
		return false
	}
	#partial switch t {
	case .Unarmed:
		return .Fists
	case .Melee:
		if dual {return .MeleeDual}
		if named(tokens, joined, POLEARM_NAMES) || length_in > 56 {return .Polearm}
		// The clips of as many hands as hold it: a bat too short for two
		// played two-handed swings, its left hand closed on nothing.
		return two_handed ? .Melee2H : .Melee1H
	case .Throwable:
		return .Throwable
	case .Item:
		if named(tokens, joined, THROW_NAMES) {return .Throwable}
		if named(tokens, joined, INJECT_NAMES) {return .Inject}
		if named(tokens, joined, PILL_NAMES) {return .Pills}
		if named(tokens, joined, BANDAGE_NAMES) {return .Bandage}
		if named(tokens, joined, EAT_NAMES) {return .Eat}
		if named(tokens, joined, DRINK_NAMES) {return .Drink}
		if named(tokens, joined, DEVICE_NAMES) {return .Device}
		if length_in > 40 {return .Shoulder}
		return two_handed ? .CarryTwoHanded : .Carry
	case .Pistol, .Revolver, .Smg, .Shotgun:
		return dual && length_in < 30 ? .DualPistols : .None
	}
	return .None
}

// The file name and up to three folders above it (StockThirdPerson.NameOf).
stock_name_of :: proc(asset: ^Weapon_Asset) -> string {
	parts := make([dynamic]string, context.temp_allocator)
	append(&parts, asset.name)
	dir := asset.source_path == "" ? "" : filepath.dir(asset.source_path)
	for i := 0; i < 3 && dir != "" && dir != "." && dir != "/"; i += 1 {
		append(&parts, filepath.base(dir))
		dir = filepath.dir(dir)
	}
	return strings.join(parts[:], " ", context.temp_allocator)
}

@(private = "file")
one_hand_named :: proc(name: string) -> bool {
	tokens := split_tokens(name)
	joined := joined_tokens(tokens)
	if has_token(tokens, "twohanded", "2h") {
		return false
	}
	return has_token(tokens, ..ONE_HAND_NAMES) || slice.contains(ONE_HAND_NAMES, joined)
}

Stock_Entry :: struct {
	role:     Animation_Role,
	sequence: string,
	variants: []string,
}

stock_sequences :: proc(style: Stock_Style) -> []Stock_Entry {
	@(static) melee1h := []Stock_Entry{{.Idle, "wi_melee_1h_idle", nil}, {.Fire, "wi_melee_1h_attack1", {"wi_melee_1h_attack2", "wi_melee_1h_attack3"}}, {.Attack2, "wi_melee_1h_attack3", nil}, {.Block, "wi_melee_1h_block", nil}}
	@(static) melee2h := []Stock_Entry{{.Idle, "wi_melee_2h_idle", nil}, {.Fire, "wi_melee_2h_attack1", {"wi_melee_2h_attack2", "wi_melee_2h_attack3"}}, {.Attack2, "wi_melee_2h_attack2", nil}, {.Block, "wi_melee_2h_block", nil}}
	@(static) polearm := []Stock_Entry{{.Idle, "wi_melee_polearm_idle", nil}, {.Fire, "wi_melee_polearm_attack1", {"wi_melee_polearm_attack2"}}, {.Attack2, "wi_melee_polearm_attack2", nil}, {.Block, "wi_melee_polearm_block", nil}}
	@(static) dual_melee := []Stock_Entry{{.Idle, "wi_melee_1h_idle", nil}, {.Fire, "wi_melee_dual_attack1", {"wi_melee_dual_attack2"}}, {.Block, "wi_melee_dual_block", nil}}
	@(static) fists := []Stock_Entry{{.Idle, "wi_fists_idle", nil}, {.Fire, "wi_fists_punch_l", {"wi_fists_punch_r"}}, {.Attack2, "wi_fists_punch2", nil}}
	@(static) dual_pistols := []Stock_Entry{{.Idle, "wi_dual_idle", nil}, {.Fire, "wi_dual_fire", nil}, {.Reload, "wi_dual_reload", nil}}
	@(static) throwable := []Stock_Entry{{.Idle, "wi_throw_idle", nil}, {.Draw, "wi_throw_equip", nil}, {.Use_Start, "wi_throw_pinpull", nil}, {.Use_Loop, "wi_throw_aim", nil}, {.Throw, "wi_throw", nil}}
	@(static) drink := []Stock_Entry{{.Idle, "wi_hold_object", nil}, {.Use, "wi_item_drink", nil}, {.Use_Start, "wi_item_drink_start", nil}, {.Use_Loop, "wi_item_drink_loop", nil}, {.Use_End, "wi_item_drink_end", nil}}
	@(static) inject := []Stock_Entry{{.Idle, "wi_hold_object", nil}, {.Use, "wi_item_inject", nil}}
	@(static) eat := []Stock_Entry{{.Idle, "wi_hold_object", nil}, {.Use, "wi_item_eat", nil}}
	@(static) pills := []Stock_Entry{{.Idle, "wi_hold_object", nil}, {.Use, "wi_item_pills", nil}}
	@(static) bandage := []Stock_Entry{{.Idle, "wi_hold_object", nil}, {.Use_Start, "wi_item_bandage_start", nil}, {.Use_Loop, "wi_item_bandage_loop", nil}, {.Use_End, "wi_item_bandage_end", nil}}
	@(static) device := []Stock_Entry{{.Idle, "wi_hold_object", nil}, {.Use_Start, "wi_item_device_start", nil}, {.Use_Loop, "wi_item_device_loop", nil}, {.Use_End, "wi_item_device_end", nil}}
	@(static) carry := []Stock_Entry{{.Idle, "wi_hold_object", nil}}
	@(static) carry2 := []Stock_Entry{{.Idle, "wi_hold_2h", nil}}
	@(static) shoulder := []Stock_Entry{{.Idle, "wi_hold_shoulder", nil}}
	switch style {
	case .None: return nil
	case .Melee1H: return melee1h
	case .Melee2H: return melee2h
	case .Polearm: return polearm
	case .MeleeDual: return dual_melee
	case .Fists: return fists
	case .DualPistols: return dual_pistols
	case .Throwable: return throwable
	case .Drink: return drink
	case .Inject: return inject
	case .Eat: return eat
	case .Pills: return pills
	case .Bandage: return bandage
	case .Device: return device
	case .Carry: return carry
	case .CarryTwoHanded: return carry2
	case .Shoulder: return shoulder
	}
	return nil
}

Character_Files :: enum u8 {
	Auto,
	Files,
	Off,
}

// The model a bake keeps retargeted clips in ends with this.
CHARACTER_CLIPS_SUFFIX :: "_clips.vmdl"

// Takes the clips of models ending with suffix off the third-person actions,
// the stock ones back in their place where they are installed.
stock_restore :: proc(s: ^Weapon_Setup, suffix: string) {
	for role, tp in s.third_person {
		if tp.source == .Sequence && strings.has_suffix(tp.model, suffix) {
			s.third_person[role] = {source = .Graph, variants = make([dynamic]string)}
		}
	}
	stock_apply(s, s.stock_style, s.stock_installed)
}

// Writes a style's stock sequences into the third-person actions, only where
// the user set nothing and only with installed sequences (StockThirdPerson.Apply).
stock_apply :: proc(s: ^Weapon_Setup, style: Stock_Style, installed: []string) {
	for role, tp in s.third_person {
		if !tp.manual && tp.source == .Sequence && tp.model == STOCK_MODEL {
			s.third_person[role] = {source = .Graph, variants = make([dynamic]string)}
		}
	}
	for e in stock_sequences(style) {
		if !slice.contains(installed, e.sequence) {
			continue
		}
		if cur, ok := s.third_person[e.role]; ok && cur.manual {
			continue
		}
		variants := make([dynamic]string)
		for v in e.variants {
			if slice.contains(installed, v) {
				append(&variants, v)
			}
		}
		s.third_person[e.role] = {source = .Sequence, model = STOCK_MODEL, sequence = e.sequence, variants = variants}
	}
}

// ---- validation ----

Check_Severity :: enum u8 {
	Ok,
	Info,
	Warning,
	Error,
}

Check_Result :: struct {
	name:      string,
	severity:  Check_Severity,
	message:   string,
	// A safe fix the CLI and window offer, "" for none.
	fix:       Check_Fix,
	fix_label: string,
}

Check_Fix :: enum u8 {
	None,
	Root_Bone,
	Remove_Animation,
	One_Handed,
	Use_Detected_Muzzle,
	Muzzle_On_Root,
	Remove_Event,
	Remove_Duplicate_Event,
}

Action_Issue :: struct {
	role:    Animation_Role,
	time:    f32,
	message: string,
}

Validation_Input :: struct {
	setup:              ^Weapon_Setup,
	analysis:           ^Weapon_Analysis,
	grip:               ^Grip_Solution,
	compile_errors:     map[string][]string,
	has_compile:        bool,
	missing_references: []string,
	compiled_sequences: []string,
	has_compiled:       bool,
	action_issues:      []Action_Issue,
}

SEVERE_PENETRATION :: f32(0.45)

// Validation.Run.
validate :: proc(input: Validation_Input, allocator := context.allocator) -> []Check_Result {
	context.allocator = allocator
	s := input.setup
	a := input.analysis
	out := make([dynamic]Check_Result)
	add :: proc(out: ^[dynamic]Check_Result, name: string, sev: Check_Severity, msg := "", fix := Check_Fix.None, label := "Auto Fix") {
		append(out, Check_Result{name, sev, msg, fix, label})
	}
	if input.has_compile {
		if len(input.compile_errors) == 0 {
			add(&out, "Compiles", .Ok)
		} else {
			for file, msgs in input.compile_errors {
				add(&out, "Compiles", .Error, fmt.aprintf("%s: %s", filepath.base(file), len(msgs) > 0 ? msgs[0] : "compile failed"))
			}
		}
	}
	if a != nil {
		sk := a.asset.skeleton
		if len(sk.bones) == 0 {
			add(&out, "Skeleton", .Error, "The model has no bones.")
		} else {
			dup := false
			for x, i in sk.bones {
				for y in sk.bones[i + 1:] {
					if strings.equal_fold(x.name, y.name) {
						dup = true
					}
				}
			}
			if dup {
				add(&out, "Skeleton", .Warning, "Bone names differ only by case; the engine may merge them.")
			} else {
				add(&out, "Skeleton", .Ok, fmt.aprintf("%d bones", len(sk.bones)))
			}
		}
		if s.root_bone == "" || index_of(sk, s.root_bone) < 0 {
			add(&out, "Root", .Error, fmt.aprintf("Root bone '%s' is missing.", s.root_bone), .Root_Bone)
		} else {
			add(&out, "Root", .Ok, s.root_bone)
		}
		lo, hi := type_typical_length(s.type)
		l := analysis_length(a)
		if l < lo * 0.5 || l > hi * 2 {
			add(&out, "Scale", .Warning, fmt.aprintf("%s in is unusual for a %s.", num1(l), strings.to_lower(weapon_type_label(s.type))))
		}
	}
	broken := 0
	for role in ROLES_ALL {
		b, ok := s.weapon_animations[role]
		if !ok || b.clip == "" || a == nil {
			continue
		}
		if find_clip(&a.asset, b.clip) == nil {
			broken += 1
			add(&out, "Animations", .Error, fmt.aprintf("%s uses '%s', which the model doesn't have.", role_label(role), b.clip), .Remove_Animation, "Remove")
		}
	}
	if input.has_compiled {
		for role in ROLES_ALL {
			if b, ok := s.weapon_animations[role]; ok && !slice.contains(input.compiled_sequences, engine_sequence(b.clip)) {
				add(&out, "Animations", .Error, fmt.aprintf("%s ('%s') did not compile into the model.", role_label(role), b.clip))
			}
		}
	}
	if is_firearm(s.type) && a != nil && len(a.asset.clips) > 0 {
		missing := make([dynamic]string, context.temp_allocator)
		for r in ROLES_REQUIRED {
			if r in s.weapon_animations {
				continue
			}
			if f, ok := role_fallback(r); ok && f in s.weapon_animations {
				continue
			}
			if r == .Reload && .Reload_Insert in s.weapon_animations {
				continue
			}
			append(&missing, role_label(r))
		}
		if len(missing) > 0 {
			add(&out, "Animations", .Warning, fmt.aprintf("No %s animation; the character's own animation plays instead.", strings.join(missing[:], ", ", context.temp_allocator)))
		} else if broken == 0 {
			add(&out, "Animations", .Ok, fmt.aprintf("%d mapped", len(s.weapon_animations)))
		}
	} else if broken == 0 {
		add(&out, "Animations", .Ok, len(s.weapon_animations) == 0 ? "static weapon" : fmt.aprintf("%d mapped", len(s.weapon_animations)))
	}
	if !s.primary.enabled {
		add(&out, "Right grip", .Error, "No firing-hand grip.")
	} else if g := input.grip; g != nil {
		q := g.right_quality
		if q.palm_penetration > SEVERE_PENETRATION || q.max_penetration > SEVERE_PENETRATION * 1.5 {
			add(&out, "Right grip", .Warning, fmt.aprintf("Right hand passes %.1f in into the weapon.", max(q.palm_penetration, q.max_penetration)))
		} else if q.touching_fingers < 2 {
			add(&out, "Right grip", .Warning, "Right fingers barely touch the grip.")
		} else if g.right_bend > MAX_WRIST_BEND {
			add(&out, "Right grip", .Warning, fmt.aprintf("Right wrist bends %.0f° against the forearm. Try Wrist vs aim or pick the grip lower.", g.right_bend))
		} else {
			add(&out, "Right grip", .Ok, s.primary.manual ? "adjusted" : s.primary.reason)
		}
	} else {
		add(&out, "Right grip", .Ok, s.primary.reason)
	}
	wants_support := s.use_support_hand && type_two_handed(s.type)
	sup, has_sup := s.support.?
	if wants_support && !has_sup {
		add(&out, "Left grip", .Warning, "No support-hand area found. Pick one on the weapon, or turn the support hand off.", .One_Handed, "One-handed")
	} else if g := input.grip; s.use_support_hand && has_sup && g != nil && g.left != nil {
		q := g.left_quality.? or_else Grasp_Quality{}
		if !g.left_reach.reached && g.left_reach.shortfall > s.ik.reach_slack {
			add(&out, "Left grip", .Warning, fmt.aprintf("Left hand can't reach the support grip (%.1f in short).", g.left_reach.shortfall))
		} else if q.palm_penetration > SEVERE_PENETRATION {
			add(&out, "Left grip", .Warning, "Left wrist penetration detected.")
		} else if g.left_bend > MAX_WRIST_BEND {
			add(&out, "Left grip", .Warning, fmt.aprintf("Left wrist bends %.0f° against the forearm.", g.left_bend))
		} else if q.hand_overlap > 0.3 {
			add(&out, "Left grip", .Warning, "Left hand overlaps the right hand.")
		} else if q.max_penetration > SEVERE_PENETRATION * 1.5 {
			add(&out, "Left grip", .Warning, fmt.aprintf("Left fingers pass %.1f in into the weapon.", q.max_penetration))
		} else {
			add(&out, "Left grip", .Ok, sup.manual ? "adjusted" : sup.reason)
		}
	} else if s.use_support_hand && has_sup {
		add(&out, "Left grip", .Ok, sup.reason)
	}
	if a != nil {
		regions := regions_detect(a, context.temp_allocator)
		check :: proc(out: ^[dynamic]Check_Result, regions: []Grip_Region, name: string, contact: Vec3) {
			for r in regions {
				if r.kind == .Forbidden && region_contains(r, contact, 0.25) {
					append(out, Check_Result{name, .Warning, fmt.aprintf("The %s hand holds the %s, which should stay clear.", strings.has_prefix(name, "Right") ? "right" : "left", r.reason), .None, "Auto Fix"})
					return
				}
			}
		}
		check(&out, regions, "Right grip", s.primary.contact)
		if s.use_support_hand && has_sup {
			check(&out, regions, "Left grip", sup.contact)
		}
	}
	// Problems that last: at least two moments of the same action.
	for role in ROLES_ALL {
		first: Maybe(Action_Issue)
		for i in input.action_issues {
			if i.role == role {
				if f, ok := first.?; !ok || i.time < f.time {
					first = i
				}
			}
		}
		if f, ok := first.?; ok {
			add(&out, fmt.aprintf("Hands in %s", role_label(role)), .Warning, fmt.aprintf("%s at %.0f%% of the animation.", f.message, f.time * 100))
		}
	}
	if is_firearm(s.type) {
		if m, ok := s.muzzle.?; !ok {
			fix := Check_Fix.None
			if a != nil && a.muzzle != nil {
				fix = .Use_Detected_Muzzle
			}
			add(&out, "Muzzle", .Error, "No muzzle point.", fix, "Use detected")
		} else if a != nil && index_of(a.asset.skeleton, m.bone) < 0 {
			add(&out, "Muzzle", .Error, fmt.aprintf("Muzzle bone '%s' is missing.", m.bone), .Muzzle_On_Root)
		} else {
			add(&out, "Muzzle", m.confidence < 0.5 && !m.manual ? .Info : .Ok, m.manual ? "placed" : "detected")
		}
		if s.type != .Revolver && s.type != .Launcher && s.eject == nil {
			add(&out, "Shell eject", .Info, "No side to throw shells from was found. Set it under Use, in Effects.")
		}
	}
	for e in s.events {
		if e.time < 0 || e.time > 1 || !(e.role in s.weapon_animations) {
			add(&out, "Events", .Warning, fmt.aprintf("%s on %s has no clip to live on.", event_label(e.kind), role_label(e.role)), .Remove_Event, "Remove")
		}
	}
	for e, i in s.events {
		for f in s.events[:i] {
			if f.role == e.role && f.kind == e.kind && math.round(f.time * 1000) == math.round(e.time * 1000) {
				add(&out, "Events", .Info, fmt.aprintf("%s is listed twice on %s.", event_label(e.kind), role_label(e.role)), .Remove_Duplicate_Event, "Remove duplicate")
				break
			}
		}
	}
	for m in input.missing_references {
		add(&out, "References", .Error, fmt.aprintf("Missing: %s", m))
	}
	return out[:]
}

// ---- names as the engine sees them ----

engine_sanitize :: proc(name: string, allocator := context.allocator) -> string {
	raw := name
	if sep := strings.last_index_byte(raw, '|'); sep >= 0 && sep < len(raw) - 1 {
		raw = raw[sep + 1:]
	}
	b := strings.builder_make(context.temp_allocator)
	for c in raw {
		strings.write_rune(&b, unicode_letter_or_digit(c) ? c : '_')
	}
	s := strings.trim(strings.to_string(b), "_")
	return strings.clone(s == "" ? "anim" : s, allocator)
}

engine_sequence :: proc(clip: string, allocator := context.allocator) -> string {
	return strings.to_lower(engine_sanitize(clip, context.temp_allocator), allocator)
}

engine_bone :: proc(bone: string, allocator := context.allocator) -> string {
	b := bone
	if hash := strings.index_byte(b, '#'); hash >= 0 {
		b = b[:hash]
	}
	out := strings.builder_make(allocator)
	for c in b {
		strings.write_rune(&out, unicode_letter_or_digit(c) || c == '_' ? c : '_')
	}
	return strings.to_string(out)
}
