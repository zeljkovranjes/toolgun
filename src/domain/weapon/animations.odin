package weapon

import "core:fmt"
import "core:math"
import "core:slice"
import "core:strconv"
import "core:strings"

clone_str :: proc(s: string, allocator := context.allocator) -> string {
	return strings.clone(s, allocator)
}

equal_fold :: proc(a, b: string) -> bool {
	return strings.equal_fold(a, b)
}

@(private = "file")
AMMO_NAMES := []string{"shell", "shells", "slug", "slugs", "round", "rounds", "bullet", "bullets", "cartridge", "cartridges", "casing", "ammo", "mag", "magazine", "clip"}

@(private = "file")
ammo_bones :: proc(a: ^Weapon_Analysis) -> []int {
	out := make([dynamic]int, context.temp_allocator)
	for b, i in a.asset.skeleton.bones {
		if !is_arm_bone(a, i) && has_token(split_tokens(b.name), ..AMMO_NAMES) {
			append(&out, i)
		}
	}
	return out[:]
}

@(private = "file")
travel_from_weapon :: proc(a: ^Weapon_Analysis, clip: ^Clip, bone: int) -> f32 {
	s := a.asset.skeleton
	root := a.root_bone >= 0 ? a.root_bone : 0
	first: Vec3
	has_first := false
	m: f32
	world := make([]XForm, len(s.bones), context.temp_allocator)
	for f in 0 ..< frame_count(clip^) {
		pose_world(s, frame(clip^, f), world)
		local := to_local(world[root], world[bone]).pos
		if !has_first {
			first = local
			has_first = true
		}
		m = max(m, distance(local, first))
	}
	return m
}

@(private = "file")
kick :: proc(a: ^Weapon_Analysis, clip: ^Clip) -> f32 {
	s := a.asset.skeleton
	bones := make([dynamic]int, context.temp_allocator)
	append(&bones, a.root_bone >= 0 ? a.root_bone : 0)
	if a.second_weapon_bone != "" {
		if sb := index_of(s, a.second_weapon_bone); sb >= 0 {
			append(&bones, sb)
		}
	}
	start := pose_world_alloc(s, frame(clip^, 0))
	world := make([]XForm, len(s.bones), context.temp_allocator)
	k: f32
	for f in 0 ..< frame_count(clip^) {
		pose_world(s, frame(clip^, f), world)
		for b in bones {
			k = max(k, distance(world[b].pos, start[b].pos))
		}
	}
	return k
}

@(private = "file")
same_motion :: proc(s: Skeleton, x, y: ^Clip) -> bool {
	nx, ny := frame_count(x^), frame_count(y^)
	if abs(nx - ny) > 1 {
		return false
	}
	n := min(nx, ny)
	wx := make([]XForm, len(s.bones), context.temp_allocator)
	wy := make([]XForm, len(s.bones), context.temp_allocator)
	for f := 0; f < n; f += max(1, n / 8) {
		pose_world(s, frame(x^, f), wx)
		pose_world(s, frame(y^, f), wy)
		for b in 0 ..< len(s.bones) {
			if distance(wx[b].pos, wy[b].pos) > 0.25 {
				return false
			}
		}
	}
	return true
}

@(private = "file")
hand_peak_speed :: proc(a: ^Weapon_Analysis, clip: ^Clip) -> f32 {
	s := a.asset.skeleton
	bones := make([dynamic]int, context.temp_allocator)
	for i in 0 ..< len(s.bones) {
		if a.arm_count == 0 || a.arm_bones[i] {
			append(&bones, i)
		}
	}
	peak: f32
	prev := make([]XForm, len(s.bones), context.temp_allocator)
	cur := make([]XForm, len(s.bones), context.temp_allocator)
	for f in 0 ..< frame_count(clip^) {
		pose_world(s, frame(clip^, f), cur)
		if f > 0 {
			for b in bones {
				peak = max(peak, distance(cur[b].pos, prev[b].pos) * clip.fps)
			}
		}
		prev, cur = cur, prev
	}
	return peak
}

@(private = "file")
travel :: proc(clip: ^Clip, bone: int, s: Skeleton) -> f32 {
	rest := s.bones[bone].rest.pos
	m: f32
	for f in 0 ..< frame_count(clip^) {
		m = max(m, distance(clip.frames[f * clip.bones + bone].pos, rest))
	}
	return m
}

@(private = "file")
guess_with :: proc(g: Animation_Guess, role: Animation_Role, conf: f32, reason: string) -> Animation_Guess {
	out := g
	out.role = role
	out.confidence = conf
	out.reason = reason
	return out
}

// The clip name is "<take> <n>" of an existing take.
@(private = "file")
is_take_part :: proc(a: ^Weapon_Analysis, name: string) -> bool {
	space := strings.last_index_byte(name, ' ')
	if space <= 0 {
		return false
	}
	if _, ok := strconv.parse_int(name[space + 1:], 10); !ok {
		return false
	}
	return find_clip(&a.asset, name[:space]) != nil
}

// Each clip's role from its name and motion, then one clip per role
// (WeaponAnalyzer.ClassifyAnimations).
classify_animations :: proc(a: ^Weapon_Analysis) {
	t := a.type.type
	firearm := is_firearm(t)
	mag := analysis_part(a, .Magazine)
	bolt := analysis_part(a, .Slide)
	if bolt == nil {bolt = analysis_part(a, .Bolt)}
	if bolt == nil {bolt = analysis_part(a, .Pump)}
	s := a.asset.skeleton
	mag_bone := mag != nil ? index_of(s, mag.bone) : -1
	bolt_bone := bolt != nil ? index_of(s, bolt.bone) : -1
	ammo := ammo_bones(a)
	max_motion: f32
	for m in a.motion {
		max_motion = max(max_motion, m.max_translation)
	}
	for &clip in a.asset.clips {
		hint := Animation_Motion_Hint {
			duration        = duration(clip),
			magazine_travel = mag_bone >= 0 ? travel(&clip, mag_bone, s) : 0,
			bolt_travel     = bolt_bone >= 0 ? travel(&clip, bolt_bone, s) : 0,
			root_travel     = a.root_bone >= 0 ? travel(&clip, a.root_bone, s) : 0,
			max_bone_motion = max_motion,
		}
		g := classify_animation(clip.name, hint)
		split := find_clip(&a.asset, take_part_name(clip.name, 0)) != nil
		if strings.has_suffix(clip.name, " start pose") {
			g = guess_with(g, .Unknown, 0, "still first frame of a take")
		} else if firearm && split {
			g = guess_with(g, .Unknown, 0, "holds several actions (its parts are used)")
		} else if firearm && is_take_part(a, clip.name) && (g.role == .Unknown || g.role == .Bolt || g.confidence < 0.6) {
			ammo_out := false
			if duration(clip) >= 0.9 && len(ammo) > 0 {
				m: f32
				for b in ammo {
					m = max(m, travel_from_weapon(a, &clip, b))
				}
				ammo_out = m > 1
			}
			if ammo_out {
				g = guess_with(g, .Reload, 0.5, "the rounds come out and go in")
			} else if duration(clip) <= 0.8 && !clip.looping && hand_peak_speed(a, &clip) > 25 {
				if k := kick(a, &clip); k > 1 && k < 10 {
					g = guess_with(g, .Fire, 0.45, "a short kick that settles back")
				} else if clip.looping {
					g = guess_with(g, .Idle, 0.55, "the hands rest")
				}
			} else if clip.looping {
				g = guess_with(g, .Idle, 0.55, "the hands rest")
			}
		} else if g.role == .Unknown || (g.role == .Idle && g.confidence < 0.6 && !clip.looping) {
			if clip.looping {
				g = guess_with(g, .Idle, 0.55, "the hands rest")
			} else if (t == .Melee || t == .Unarmed) && duration(clip) < 2.2 && hand_peak_speed(a, &clip) > 60 {
				g = guess_with(g, .Fire, 0.5, "a fast swing of the hands")
			}
		}
		append(&a.animations, g)
	}
	for &g in a.animations {
		if g.role == .Unknown || role_applies_to(g.role, t) {
			continue
		}
		c := find_clip(&a.asset, g.animation)
		replacement := Animation_Role.Unknown
		if t == .Item && c != nil && !c.looping {
			replacement = .Use
		} else if g.role == .Melee {
			replacement = .Fire
		}
		reason := g.reason
		if replacement != .Unknown {
			reason = fmt.aprintf("%s (as %s)", g.reason, strings.to_lower(role_label_for(replacement, t)))
		}
		g = guess_with(g, replacement, g.confidence * 0.8, reason)
	}
	assigned := assign_animations(a.animations[:], .First_Person, context.temp_allocator)
	for role, g in assigned {
		a.assigned[role] = g
	}
	clip_assigned :: proc(a: ^Weapon_Analysis, name: string) -> bool {
		for _, v in a.assigned {
			if v.animation == name {
				return true
			}
		}
		return false
	}
	if t == .Item && !(.Use in a.assigned) {
		longest: ^Clip
		for &c in a.asset.clips {
			if !c.looping && !clip_assigned(a, c.name) && (longest == nil || duration(c) > duration(longest^)) {
				longest = &c
			}
		}
		if longest != nil && duration(longest^) > 0.5 {
			a.assigned[.Use] = {longest.name, .Use, 0.45, "the item's longest action", .Any}
		}
	}
	if take_use, ok := a.assigned[.Use]; t == .Item && ok {
		parts := make([dynamic]^Clip, context.temp_allocator)
		prefix := strings.concatenate({take_use.animation, " "}, context.temp_allocator)
		for &c in a.asset.clips {
			if strings.has_prefix(c.name, prefix) {
				if _, num := strconv.parse_int(c.name[len(prefix):], 10); num {
					append(&parts, &c)
				}
			}
		}
		if len(parts) >= 4 {
			longest: ^Clip
			for c in parts {
				if !c.looping && (longest == nil || duration(c^) > duration(longest^)) {
					longest = c
				}
			}
			if longest != nil {
				a.assigned[.Use] = {longest.name, .Use, 0.45, fmt.aprintf("the longest action in %s", take_use.animation), .Any}
			}
		}
	}
	if rest_idle, ok := a.assigned[.Idle]; t == .Item && ok && rest_idle.reason == "the hands rest" {
		if whole, ok2 := a.assigned[.Use]; ok2 {
			if sp := find_clip(&a.asset, take_start_pose_name(whole.animation)); sp != nil {
				a.assigned[.Idle] = {sp.name, .Idle, 0.5, "the pose the use starts from", .Any}
			}
		}
	}
	if !firearm {
		attacks := make([dynamic]Animation_Guess, context.temp_allocator)
		for g in a.animations {
			if (g.role == .Fire || g.role == .Melee) && g.confidence >= 0.45 {
				append(&attacks, g)
			}
		}
		slice.stable_sort_by(attacks[:], proc(x, y: Animation_Guess) -> bool {
			if x.confidence != y.confidence {
				return x.confidence > y.confidence
			}
			return ordinal_ignore_case_less(x.animation, y.animation)
		})
		if !(.Fire in a.assigned) && len(attacks) > 0 {
			g := attacks[0]
			g.role = .Fire
			a.assigned[.Fire] = g
		}
		delete_key(&a.assigned, Animation_Role.Melee)
		if main, ok := a.assigned[.Fire]; ok {
			main_clip := find_clip(&a.asset, main.animation)
			more := make([dynamic]string)
			for g in attacks {
				if g.animation == main.animation || slice.contains(more[:], g.animation) {
					continue
				}
				other := find_clip(&a.asset, g.animation)
				if main_clip != nil && other != nil && same_motion(a.asset.skeleton, main_clip, other) {
					continue
				}
				append(&more, g.animation)
			}
			slice.sort_by(more[:], ordinal_ignore_case_less)
			if len(more) > 0 {
				a.variants[.Fire] = more
			}
		}
	}
	if shot, ok := a.assigned[.Fire]; firearm && ok && shot.reason == "a short kick that settles back" {
		more := make([dynamic]string)
		for g in a.animations {
			if g.role == .Fire && g.reason == shot.reason && g.animation != shot.animation && !slice.contains(more[:], g.animation) {
				append(&more, g.animation)
			}
		}
		slice.sort_by(more[:], ordinal_ignore_case_less)
		if len(more) > 0 {
			a.variants[.Fire] = more
		}
	}
	if heavy, ok := a.assigned[.Attack2]; ok {
		more := make([dynamic]string)
		for g in a.animations {
			if g.role == .Attack2 && g.animation != heavy.animation && !slice.contains(more[:], g.animation) {
				append(&more, g.animation)
			}
		}
		if len(more) > 0 {
			a.variants[.Attack2] = more
		}
	}
}

// StringComparer.OrdinalIgnoreCase ordering.
ordinal_ignore_case_less :: proc(x, y: string) -> bool {
	xl := strings.to_upper(x, context.temp_allocator)
	yl := strings.to_upper(y, context.temp_allocator)
	return xl < yl
}

// ---- dual weapons ----

Dual_Pair :: struct {
	right, left:    int,
	left_triangles: []int,
}

@(private = "file")
BODY_WORDS := []string{"shoulder", "clavicle", "collar", "arm", "upperarm", "forearm", "lowerarm", "elbow", "hand", "wrist", "palm", "finger", "thumb", "index", "middle", "ring", "pinky", "pink", "point", "thigh", "leg", "upleg", "calf", "shin", "knee", "foot", "ankle", "toe", "ball", "hip", "pelvis", "spine", "chest", "neck", "head", "eye", "ear", "brow", "lid", "cheek", "lip", "breast", "pec", "scapula", "twist", "ik", "pole", "goal", "target"}

@(private = "file")
is_separator :: proc(c: u8) -> bool {
	return c == ' ' || c == '_' || c == '.' || c == '-'
}

@(private = "file")
is_upper :: proc(c: u8) -> bool {return c >= 'A' && c <= 'Z'}
@(private = "file")
is_lower :: proc(c: u8) -> bool {return c >= 'a' && c <= 'z'}
@(private = "file")
is_digit :: proc(c: u8) -> bool {return c >= '0' && c <= '9'}

// A name's side and its name without it ("gun_L", "LeftGun"); false for none.
side_of_name :: proc(name: string) -> (base: string, side: u8, ok: bool) {
	if len(strings.trim_space(name)) == 0 || len(name) < 3 {
		return
	}
	lower := strings.to_lower(name, context.temp_allocator)
	result :: proc(rest: string, side: u8) -> (string, u8, bool) {
		return strings.trim(strings.to_lower(rest, context.temp_allocator), " _.-"), side, true
	}
	for w in ([]struct {
			word: string,
			side: u8,
		}{{"left", 'L'}, {"right", 'R'}}) {
		if strings.has_suffix(lower, w.word) && len(lower) > len(w.word) {
			at := len(name) - len(w.word)
			if is_separator(name[at - 1]) || (is_upper(name[at]) && is_lower(name[at - 1])) {
				return result(name[:at], w.side)
			}
		}
		if strings.has_prefix(lower, w.word) && len(lower) > len(w.word) {
			next := name[len(w.word)]
			if is_separator(next) || (is_upper(next) && is_lower(name[len(w.word) - 1])) {
				return result(name[len(w.word):], w.side)
			}
		}
	}
	last := name[len(name) - 1]
	if last == 'L' || last == 'R' || last == 'l' || last == 'r' {
		before := name[len(name) - 2]
		if is_separator(before) || (is_upper(last) && (is_lower(before) || is_digit(before))) {
			up := last >= 'a' ? last - 32 : last
			return result(name[:len(name) - 1], up)
		}
	}
	first := name[0]
	if (first == 'L' || first == 'R' || first == 'l' || first == 'r') && is_separator(name[1]) {
		up := first >= 'a' ? first - 32 : first
		return result(name[1:], up)
	}
	return
}

// Two copies of the weapon, one per hand (DualWeapons.Find).
find_dual_weapons :: proc(asset: ^Weapon_Asset, arms: []bool, tris: []int) -> (pair: Dual_Pair, ok: bool) {
	s := asset.skeleton
	owner := make([][dynamic]int, len(s.bones), context.temp_allocator)
	for t in tris {
		b := triangle_bone(asset.mesh, t)
		for x := b; x >= 0; x = s.bones[x].parent {
			if owner[x] == nil {
				owner[x] = make([dynamic]int, context.temp_allocator)
			}
			append(&owner[x], t)
		}
	}
	Lr :: struct {
		l, r: int,
	}
	sides := make(map[string]Lr, 8, context.temp_allocator)
	order := make([dynamic]string, context.temp_allocator)
	for b, i in s.bones {
		if arms[i] || owner[i] == nil {
			continue
		}
		base, side, side_ok := side_of_name(b.name)
		if !side_ok || len(base) < 2 {
			continue
		}
		if has_token(split_tokens(base), ..BODY_WORDS) {
			continue
		}
		pr := sides[base]
		if !(base in sides) {
			append(&order, base)
		}
		if side == 'L' {
			pr.l = i + 1
		} else {
			pr.r = i + 1
		}
		sides[base] = pr
	}
	best_count := 0
	for base in order {
		pr := sides[base]
		if pr.l == 0 || pr.r == 0 {
			continue
		}
		l, r := pr.l - 1, pr.r - 1
		ss := s
		if descends(&ss, l, r) || descends(&ss, r, l) {
			continue
		}
		left, right := owner[l], owner[r]
		small := min(len(left), len(right))
		large := max(len(left), len(right))
		if small < 12 || f32(small) < f32(large) * 0.65 {
			continue
		}
		if f32(len(left) + len(right)) < f32(len(tris)) * 0.6 {
			continue
		}
		if len(left) + len(right) > best_count {
			best_count = len(left) + len(right)
			pair = {r, l, slice.clone(left[:])}
			ok = true
		}
	}
	return
}

// ---- takes holding several actions ----

TAKE_MIN_PART_FRAMES :: 6
TAKE_MIN_REST_SECONDS :: f32(0.4)

Take_Part :: struct {
	start, end: int,
	rest:       bool,
}

take_part_frames :: proc "contextless" (p: Take_Part) -> int {
	return p.end - p.start + 1
}

take_part_name :: proc(take: string, index: int, allocator := context.temp_allocator) -> string {
	return fmt.aprintf("%s %d", take, index + 1, allocator = allocator)
}

take_start_pose_name :: proc(take: string, allocator := context.temp_allocator) -> string {
	return fmt.aprintf("%s start pose", take, allocator = allocator)
}

take_candidate :: proc(asset: ^Weapon_Asset, clip: ^Clip) -> bool {
	if frame_count(clip^) < 60 {
		return false
	}
	named := 0
	for c in asset.clips {
		if classify_animation(c.name, allocator = context.temp_allocator).role != .Unknown {
			named += 1
		}
	}
	if len(asset.clips) > 3 && named >= 2 {
		return false
	}
	role := classify_animation(clip.name, allocator = context.temp_allocator).role
	return role == .Unknown || role == .Idle || duration(clip^) > 8
}

// The actions inside a take: joins (pose jumps, held duplicates) and rests
// cut it; tiny parts join their neighbour (TakeSplitter.Parts).
take_parts :: proc(s: Skeleton, clip: ^Clip, allocator := context.allocator) -> []Take_Part {
	n := frame_count(clip^)
	out := make([dynamic]Take_Part, allocator)
	if n < 2 {
		append(&out, Take_Part{0, max(0, n - 1), false})
		return out[:]
	}
	nb := len(s.bones)
	worlds := make([]XForm, n * nb, context.temp_allocator)
	for f in 0 ..< n {
		pose_world(s, frame(clip^, f), worlds[f * nb:(f + 1) * nb])
	}
	jump := make([]f32, n, context.temp_allocator)
	for f in 1 ..< n {
		sum: f32
		for b in 0 ..< nb {
			sum += distance(worlds[f * nb + b].pos, worlds[(f - 1) * nb + b].pos)
		}
		jump[f] = sum / f32(nb)
	}
	cuts := make(map[int]bool, 16, context.temp_allocator)
	for f in 1 ..< n {
		prev: f32 = f > 1 ? jump[f - 1] : 0
		next: f32 = f + 1 < n ? jump[f + 1] : 0
		if jump[f] > 0.25 && jump[f] > 4 * max(prev, next) {
			cuts[f] = true
		} else if jump[f] < 1e-4 && (prev > 0.02 || next > 0.02) {
			cuts[f] = true
		}
	}
	sorted := slice.clone(jump[1:], context.temp_allocator)
	slice.sort(sorted)
	busy := sorted[int(f32(len(sorted)) * 0.9)]
	still := max(0.004, busy * 0.12)
	min_rest := max(3, int(round_half_even(TAKE_MIN_REST_SECONDS * clip.fps)))
	Rest :: struct {
		start, end: int,
	}
	rests := make([dynamic]Rest, context.temp_allocator)
	for f := 1; f < n; {
		if jump[f] >= still {
			f += 1
			continue
		}
		st := f
		for f < n && jump[f] < still {
			f += 1
		}
		if f - st >= min_rest {
			append(&rests, Rest{st, f - 1})
		}
	}
	for r in rests {
		cuts[r.start] = true
		if r.end + 1 < n {
			cuts[r.end + 1] = true
		}
	}
	bounds := make([dynamic]int, context.temp_allocator)
	append(&bounds, 0)
	keys := make([dynamic]int, context.temp_allocator)
	for c in cuts {
		if c > 0 && c < n {
			append(&keys, c)
		}
	}
	slice.sort(keys[:])
	append(&bounds, ..keys[:])
	append(&bounds, n)
	for i := 0; i + 1 < len(bounds); i += 1 {
		start := bounds[i]
		end := bounds[i + 1] - 1
		if end < start {
			continue
		}
		rest := false
		for r in rests {
			if r.start <= start && end <= r.end {
				rest = true
			}
		}
		if len(out) > 0 && end - start + 1 < TAKE_MIN_PART_FRAMES {
			out[len(out) - 1].end = end
			continue
		}
		if len(out) > 0 && take_part_frames(out[len(out) - 1]) < TAKE_MIN_PART_FRAMES {
			last := out[len(out) - 1]
			out[len(out) - 1] = {last.start, end, rest}
			continue
		}
		append(&out, Take_Part{start, end, rest})
	}
	if len(out) == 0 {
		append(&out, Take_Part{0, n - 1, false})
	}
	return out[:]
}

// MathF.Round: to the nearest even integer on a tie.
round_half_even :: proc(x: f32) -> f32 {
	f := math.floor(x)
	d := x - f
	if d > 0.5 {
		return f + 1
	}
	if d < 0.5 {
		return f
	}
	return math.mod(f, 2) == 0 ? f : f + 1
}

take_parts_from_starts :: proc(clip: ^Clip, starts: []int, allocator := context.allocator) -> []Take_Part {
	n := frame_count(clip^)
	list := make([dynamic]int, context.temp_allocator)
	for s in starts {
		if s > 0 && s < n && !slice.contains(list[:], s) {
			append(&list, s)
		}
	}
	slice.sort(list[:])
	inject_at(&list, 0, 0)
	out := make([]Take_Part, len(list), allocator)
	for s, i in list {
		out[i] = {s, (i + 1 < len(list) ? list[i + 1] : n) - 1, false}
	}
	return out
}

// The first frame where the take holds still (TakeSplitter.SettledFrame).
settled_frame :: proc(s: Skeleton, take: ^Clip) -> int {
	n := frame_count(take^)
	if n < 8 {
		return 0
	}
	nb := len(s.bones)
	worlds := make([]XForm, n * nb, context.temp_allocator)
	for f in 0 ..< n {
		pose_world(s, frame(take^, f), worlds[f * nb:(f + 1) * nb])
	}
	speed := make([]f32, n, context.temp_allocator)
	for i in 1 ..< n {
		for b in 0 ..< nb {
			speed[i] = max(speed[i], distance(worlds[i * nb + b].pos, worlds[(i - 1) * nb + b].pos))
		}
	}
	peak := slice.max(speed)
	if peak <= 1e-6 {
		return 0
	}
	still := peak * 0.1
	hold := max(3, int(round_half_even(take.fps * 0.1)))
	settled :: proc(speed: []f32, f, hold, n: int, still: f32) -> bool {
		for i in f + 1 ..< f + 1 + min(hold, n - f - 1) {
			if speed[i] > still {
				return false
			}
		}
		return true
	}
	if settled(speed, 0, hold, n, still) {
		return 0
	}
	for f in 1 ..< n / 2 {
		if settled(speed, f, hold, n, still) {
			return f
		}
	}
	return 0
}

take_start_pose :: proc(take: ^Clip, s: Maybe(Skeleton), allocator := context.allocator) -> Clip {
	sk, has := s.?
	f := has ? settled_frame(sk, take) : 0
	src := frame(take^, f)
	count := max(2, int(round_half_even(take.fps)))
	frames := make([]XForm, count * take.bones, allocator)
	for i in 0 ..< count {
		copy(frames[i * take.bones:], src)
	}
	return {take_start_pose_name(take.name, allocator), take.fps, take.native_fps, true, take.bones, frames}
}

// The asset with each split take's parts (and its start pose) as clips.
take_apply :: proc(asset: ^Weapon_Asset, splits: map[string][]Take_Part, allocator := context.allocator) -> Weapon_Asset {
	context.allocator = allocator
	if len(splits) == 0 {
		return asset^
	}
	clips := make([dynamic]Clip)
	append(&clips, ..asset.clips)
	names := make([dynamic]string, context.temp_allocator)
	has_name :: proc(names: []string, n: string) -> bool {
		for x in names {
			if strings.equal_fold(x, n) {
				return true
			}
		}
		return false
	}
	for c in asset.clips {
		append(&names, c.name)
	}
	added := 0
	for &take in asset.clips {
		if take.name in splits && frame_count(take) > 0 {
			sp := take_start_pose_name(take.name)
			if !has_name(names[:], sp) {
				append(&names, sp)
				append(&clips, take_start_pose(&take, asset.skeleton))
			}
		}
	}
	for &take in asset.clips {
		parts, ok := splits[take.name]
		if !ok || len(parts) < 2 {
			continue
		}
		for part, i in parts {
			name := take_part_name(take.name, i, allocator)
			if has_name(names[:], name) || part.start < 0 || part.end >= frame_count(take) || part.end < part.start {
				continue
			}
			append(&names, name)
			frames := slice.clone(take.frames[part.start * take.bones:(part.end + 1) * take.bones])
			append(&clips, Clip{name, take.fps, take.native_fps, part.rest, take.bones, frames})
			added += 1
		}
	}
	if added == 0 {
		return asset^
	}
	out := asset^
	out.clips = clips[:]
	out.notes = make([dynamic]string)
	append(&out.notes, ..asset.notes[:])
	split_count := 0
	for _, p in splits {
		if len(p) >= 2 {
			split_count += 1
		}
	}
	append(&out.notes, fmt.aprintf("Split %d take%s into %d actions.", split_count, split_count == 1 ? "" : "s", added))
	return out
}
