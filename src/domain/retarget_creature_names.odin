package domain

import "core:strings"

@(private)
Pos_Modifier :: enum u8 {
	None,
	Front,
	Back,
	Mid,
}

@(private)
Parsed_Name :: struct {
	tokens:            [24]string,
	token_count:       int,
	side:              Side,
	pos:               Pos_Modifier,
	leg_pair:          int,
	seg_num:           int,
	has_seg:           bool,
	has_avg:           bool,
	has_quad_noun:     bool,
	has_limb_noun:     bool,
	has_creature_qual: bool,
	has_tip_anatomy:   bool,
	has_helper:        bool,
	has_elbow_knee:    bool,
	has_other_helper:  bool,
	is_mmd_ik:         bool,
}

// Canonical semantic bone key for creature and humanoid fallback matching
// across DCC naming conventions, distinguishing front/back/mid legs, side,
// and segment numbers. Returns "" for unknown, generic, or helper bones.
creature_bone_key :: proc(name: string, allocator := context.temp_allocator) -> string {
	buf: [192]byte
	parsed := parse_creature_name(name, buf[:])
	if parsed.is_mmd_ik || parsed.has_other_helper || parsed.token_count == 0 {
		return ""
	}
	t := parsed.tokens[:parsed.token_count]
	if is_rejected_non_body(t) {
		return ""
	}

	has_wing := has_any_tok(t, {"wing", "pinion", "elytra", "elytron"})
	has_upper := has_any_tok(t, {"upper", "up"})
	has_lower := has_any_tok(t, {"lower", "low", "down"})
	has_tip := has_tok(t, "tip")
	has_mid := has_tok(t, "mid")
	has_feather := has_any_tok(t, {"feather", "pinion", "primary", "secondary", "alula"})

	// Only allow "tip" on anatomical tip chains; elsewhere it is a leaf marker.
	if has_tip && !parsed.has_tip_anatomy {
		return ""
	}
	// Standalone "feather" without wing/tail context is ambiguous accessory/hair.
	if has_feather && !has_wing && !has_tok(t, "tail") {
		return ""
	}
	// "pectoral" without "fin" is a corrective chest/muscle helper.
	if has_any_tok(t, {"pectoral", "pectorals"}) && !has_tok(t, "fin") {
		return ""
	}
	// "ulna" / "bicep" without front/fore/wing context are ValveBiped-style corrective helpers.
	if has_any_tok(t, {"ulna", "bicep"}) && parsed.pos == .None && !has_wing {
		return ""
	}

	side := parsed.side
	pos := parsed.pos
	has_seg := parsed.has_seg
	seg_num := parsed.seg_num

	// 1. Wing family (takes precedence over fingers, arm, hand, feather).
	if has_wing {
		if has_any_tok(t, {"elytra", "elytron"}) {
			return format_key(allocator, "", "elytra", "", has_seg, seg_num, side)
		}
		if pos != .None {
			return format_key(allocator, pos_prefix(pos), "wing", "", has_seg, seg_num, side)
		}
		sub := ""
		switch {
		case has_tip:
			return format_key(allocator, "", "wing", "tip", false, 0, side)
		case has_feather:
			sub = "feather"
		case has_any_tok(t, {"thumb", "pollex"}):
			sub = "thumb"
		case has_any_tok(t, {"index", "pointer"}):
			sub = "index"
		case has_tok(t, "middle"):
			sub = "middle"
		case has_tok(t, "ring"):
			sub = "ring"
		case has_any_tok(t, {"pinky", "pinkie", "little"}):
			sub = "pinky"
		case has_any_tok(t, {"clavicle", "collar", "scapula", "shoulder"}):
			sub = "clavicle"
		case has_any_tok(t, {"forearm", "elbow", "radius", "ulna"}) || (has_lower && has_tok(t, "arm")):
			sub = "forearm"
		case has_any_tok(t, {"hand", "wrist", "palm", "carpus", "metacarpus"}):
			sub = "hand"
		case has_any_tok(t, {"humerus", "arm"}) || has_upper:
			sub = "upper"
		case has_mid && !has_seg:
			return format_key(allocator, "", "wing", "mid", false, 0, side)
		}
		return format_key(allocator, "", "wing", sub, has_seg, seg_num, side)
	}

	// 2. Antennae & arthropod mouthparts.
	if has_any_tok(t, {"antenna", "antennae", "feeler"}) {
		if has_tip {
			return format_key(allocator, "", "antenna", "tip", false, 0, side)
		}
		if has_mid && !has_seg {
			return format_key(allocator, "", "antenna", "mid", false, 0, side)
		}
		return format_key(allocator, "", "antenna", "", has_seg, seg_num, side)
	}
	if has_any_tok(t, {"pedipalp", "palp"}) {
		return format_key(allocator, "", "pedipalp", "", has_seg, seg_num, side)
	}
	if has_any_tok(t, {"chelicera", "chelicerae"}) {
		return format_key(allocator, "", "chelicera", "", has_seg, seg_num, side)
	}
	if has_tok(t, "fang") {
		return format_key(allocator, "", "fang", "", has_seg, seg_num, side)
	}

	// 3. Aquatic & tentacle appendages.
	if has_tok(t, "flipper") {
		return format_key(allocator, pos_prefix(pos), "flipper", "", has_seg, seg_num, side)
	}
	if has_tok(t, "fin") {
		switch {
		case has_tok(t, "pectoral"):
			return format_key(allocator, "", "pectoral_fin", "", has_seg, seg_num, side)
		case has_any_tok(t, {"pelvic", "ventral"}):
			return format_key(allocator, "", "pelvic_fin", "", has_seg, seg_num, side)
		case has_tok(t, "dorsal"):
			return format_key(allocator, "", "dorsal_fin", "", has_seg, seg_num, .None)
		case has_any_tok(t, {"caudal", "tail"}):
			return format_key(allocator, "", "caudal_fin", "", has_seg, seg_num, .None)
		case has_tok(t, "anal"):
			return format_key(allocator, "", "anal_fin", "", has_seg, seg_num, .None)
		case has_tok(t, "adipose"):
			return format_key(allocator, "", "adipose_fin", "", has_seg, seg_num, .None)
		}
		return format_key(allocator, "", "fin", "", has_seg, seg_num, side)
	}
	if has_any_tok(t, {"tentacle", "tendril"}) {
		if has_tip {
			return format_key(allocator, "", "tentacle", "tip", false, 0, side)
		}
		return format_key(allocator, "", "tentacle", "", has_seg, seg_num, side)
	}

	// 4. Multiped numbered legs (e.g. spider/insect leg_01_L .. leg_04_foot_R).
	if parsed.leg_pair > 0 && pos == .None {
		sub := ""
		switch {
		case has_any_tok(t, {"coxa", "hip", "pelvis"}):
			sub = "coxa"
		case has_tok(t, "trochanter"):
			sub = "trochanter"
		case has_any_tok(t, {"femur", "thigh"}) || has_upper:
			sub = "thigh"
		case has_any_tok(t, {"patella", "stifle"}):
			sub = "patella"
		case has_any_tok(t, {"tibia", "fibula", "calf", "shin", "knee"}) || has_lower:
			sub = "calf"
		case has_any_tok(t, {"ankle", "hock", "tarsus", "metatarsus"}):
			sub = "hock"
		case has_any_tok(t, {"foot", "feet", "paw", "hoof"}):
			sub = "foot"
		case has_any_tok(t, {"toe", "toes", "claw"}):
			sub = "toe"
		}
		return format_multiped_key(allocator, parsed.leg_pair, sub, has_seg, seg_num, side)
	}

	// 5. Positioned quadruped/hexapod limbs (front / back / mid).
	if pos != .None && (parsed.has_limb_noun || has_any_tok(t, {"hip", "pelvis", "bicep", "ulna"})) {
		pfx := pos_prefix(pos)
		noun := ""
		switch {
		case has_any_tok(t, {"clavicle", "collar", "scapula", "shoulder"}):
			noun = "clavicle"
		case has_any_tok(t, {"thigh", "femur", "humerus", "bicep", "hip", "pelvis"}) || (has_upper && has_any_tok(t, {"leg", "arm"})) || (has_tok(t, "arm") && !has_tok(t, "forearm") && !has_lower):
			noun = "thigh"
		case has_any_tok(t, {"calf", "shin", "tibia", "fibula", "forearm", "knee", "elbow", "stifle", "radius", "ulna", "patella"}) || (has_lower && has_any_tok(t, {"leg", "arm"})):
			noun = "calf"
		case has_any_tok(t, {"hock", "tarsus", "metatarsus", "carpus", "metacarpus", "cannon", "fetlock"}):
			noun = "hock"
		case has_tok(t, "pastern"):
			noun = "pastern"
		case has_any_tok(t, {"toe", "toes", "claw", "talon", "dewclaw", "ball", "digit", "thumb", "index", "middle", "ring", "pinky", "pinkie", "little"}):
			noun = "toe"
		case has_any_tok(t, {"paw", "foot", "feet", "hoof", "ankle", "wrist", "hand", "palm"}):
			noun = "foot"
		case has_tok(t, "leg"):
			noun = "leg"
		}
		if noun != "" {
			return format_key(allocator, pfx, noun, "", has_seg, seg_num, side)
		}
	}

	// 6. Tail (must precede finger "middle" so tail_middle never becomes finger).
	if has_any_tok(t, {"tail", "coccyx", "caudal"}) {
		if has_feather {
			return format_key(allocator, "", "tail_feather", "", has_seg, seg_num, side)
		}
		if has_tip {
			return format_key(allocator, "", "tail", "tip", false, 0, side)
		}
		if has_mid && !has_seg {
			return format_key(allocator, "", "tail", "mid", false, 0, side)
		}
		return format_key(allocator, "", "tail", "", has_seg, seg_num, side)
	}

	// 7. Toes (must precede fingers so little_toe / toe_pinky / hind_thumb stay toes).
	if has_any_tok(t, {"toe", "toes", "dewclaw", "talon", "claw", "ball"}) ||
	   (pos == .Back && has_any_tok(t, {"thumb", "index", "middle", "ring", "pinky", "pinkie", "little"})) {
		return format_key(allocator, pos_prefix(pos), "toe", "", has_seg, seg_num, side)
	}

	// 8. Unpositioned legs (biped, bird, digitigrade).
	if has_any_tok(t, {"thigh", "femur", "upleg"}) || (has_upper && has_tok(t, "leg")) || (has_tok(t, "hip") && side != .None) {
		return format_key(allocator, "", "thigh", "", has_seg, seg_num, side)
	}
	if has_tok(t, "pastern") {
		return format_key(allocator, "", "pastern", "", has_seg, seg_num, side)
	}
	if has_any_tok(t, {"hock", "tarsus", "metatarsus", "carpus", "metacarpus", "cannon", "fetlock"}) {
		return format_key(allocator, "", "hock", "", has_seg, seg_num, side)
	}
	if has_any_tok(t, {"calf", "shin", "tibia", "fibula", "knee", "stifle", "patella"}) || (has_lower && has_tok(t, "leg")) {
		return format_key(allocator, "", "calf", "", has_seg, seg_num, side)
	}
	if has_any_tok(t, {"foot", "feet", "paw", "hoof", "ankle"}) {
		return format_key(allocator, "", "foot", "", has_seg, seg_num, side)
	}
	if has_tok(t, "leg") && !has_any_tok(t, {"hand", "arm"}) {
		return format_key(allocator, "", "calf", "", has_seg, seg_num, side)
	}

	// 9. Trunk & head parts (must precede finger "middle" so spine_middle / chest_mid stay trunk).
	if has_any_tok(t, {"pelvis", "hips", "sacrum"}) || (has_tok(t, "hip") && side == .None) {
		return strings.clone("hips", allocator)
	}
	if has_any_tok(t, {"chest", "torso", "ribcage", "sternum"}) {
		if has_upper {
			return format_key(allocator, "", "upper_chest", "", has_seg, seg_num, .None)
		}
		return format_key(allocator, "", "chest", "", has_seg, seg_num, .None)
	}
	if has_tok(t, "thorax") {
		return format_key(allocator, "", "thorax", "", has_seg, seg_num, .None)
	}
	if has_any_tok(t, {"abdomen", "waist", "belly"}) {
		if has_upper {
			return format_key(allocator, "", "abdomen_upper", "", has_seg, seg_num, .None)
		}
		return format_key(allocator, "", "abdomen", "", has_seg, seg_num, .None)
	}
	if has_tok(t, "lumbar") {
		return format_key(allocator, "", "lumbar", "", has_seg, seg_num, .None)
	}
	if has_any_tok(t, {"spine", "backbone"}) {
		return format_key(allocator, "", "spine", "", has_seg, seg_num, .None)
	}
	if has_tok(t, "back") && !parsed.has_limb_noun {
		if has_upper {
			return format_key(allocator, "", "chest", "", has_seg, seg_num, .None)
		}
		return format_key(allocator, "", "spine", "", has_seg, seg_num, .None)
	}
	if has_any_tok(t, {"neck", "cervical"}) {
		return format_key(allocator, "", "neck", "", has_seg, seg_num, .None)
	}
	if has_any_tok(t, {"head", "cranium", "skull"}) {
		return format_key(allocator, "", "head", "", has_seg, seg_num, .None)
	}
	if has_any_tok(t, {"jaw", "mandible", "maxilla"}) {
		if has_upper || has_tok(t, "maxilla") {
			return strings.clone("upper_jaw", allocator)
		}
		return strings.clone("jaw", allocator)
	}
	if has_any_tok(t, {"snout", "muzzle", "beak", "bill", "rostrum"}) {
		return format_key(allocator, "", "snout", "", has_seg, seg_num, .None)
	}
	if has_tok(t, "tongue") {
		if has_tip {
			return strings.clone("tongue_tip", allocator)
		}
		return format_key(allocator, "", "tongue", "", has_seg, seg_num, .None)
	}
	if has_any_tok(t, {"ear", "pinna"}) {
		if has_tip {
			return format_key(allocator, "", "ear", "tip", false, 0, side)
		}
		if has_mid && !has_seg {
			return format_key(allocator, "", "ear", "mid", false, 0, side)
		}
		return format_key(allocator, "", "ear", "", has_seg, seg_num, side)
	}
	if has_tok(t, "horn") {
		return format_key(allocator, "", "horn", "", has_seg, seg_num, side)
	}
	if has_tok(t, "antler") {
		return format_key(allocator, "", "antler", "", has_seg, seg_num, side)
	}

	// 10. Fingers (precede hand/palm so HandThumb1 / hand_index_01_L resolve to finger).
	switch {
	case has_any_tok(t, {"thumb", "pollex"}):
		return format_key(allocator, "", "thumb", "", has_seg, seg_num, side)
	case has_any_tok(t, {"index", "pointer"}):
		return format_key(allocator, "", "index", "", has_seg, seg_num, side)
	case has_tok(t, "middle"):
		return format_key(allocator, "", "middle", "", has_seg, seg_num, side)
	case has_tok(t, "ring"):
		return format_key(allocator, "", "ring", "", has_seg, seg_num, side)
	case has_any_tok(t, {"pinky", "pinkie", "little"}):
		return format_key(allocator, "", "pinky", "", has_seg, seg_num, side)
	case has_tok(t, "finger"):
		if has_seg {
			digit_group := seg_num / (seg_num >= 10 ? 10 : 1)
			seg_sub := seg_num >= 10 ? seg_num % 10 : 0
			has_sub := seg_num >= 10 && seg_sub > 0
			switch digit_group {
			case 0:
				return format_key(allocator, "", "thumb", "", has_sub, seg_sub, side)
			case 1:
				return format_key(allocator, "", "index", "", has_sub, seg_sub, side)
			case 2:
				return format_key(allocator, "", "middle", "", has_sub, seg_sub, side)
			case 3:
				return format_key(allocator, "", "ring", "", has_sub, seg_sub, side)
			case 4:
				return format_key(allocator, "", "pinky", "", has_sub, seg_sub, side)
			}
		}
		return format_key(allocator, "", "finger", "", has_seg, seg_num, side)
	}

	// 11. Humanoid / winged-humanoid arms & hands.
	if has_any_tok(t, {"clavicle", "collar", "scapula", "shoulder"}) {
		return format_key(allocator, "", "clavicle", "", has_seg, seg_num, side)
	}
	if has_any_tok(t, {"hand", "wrist", "palm", "fist"}) {
		return format_key(allocator, "", "hand", "", has_seg, seg_num, side)
	}
	if has_any_tok(t, {"forearm", "lowerarm", "forarm", "elbow"}) || (has_lower && has_tok(t, "arm")) {
		return format_key(allocator, "", "forearm", "", has_seg, seg_num, side)
	}
	if has_any_tok(t, {"upperarm", "humerus", "arm"}) {
		return format_key(allocator, "", "upper_arm", "", has_seg, seg_num, side)
	}

	return ""
}

// Parses a bone name into normalized, compound-expanded lowercase tokens and
// side/position/segment metadata for both read_name and creature_bone_key.
@(private)
parse_creature_name :: proc(full: string, storage: []byte) -> (p: Parsed_Name) {
	text := full
	if i := strings.last_index_any(text, ":|\\/"); i >= 0 {
		text = text[i + 1:]
	}
	p.is_mmd_ik = strings.contains(text, "ＩＫ")
	if strings.has_prefix(text, "左") {
		p.side = .Left
		text = text[len("左"):]
	} else if strings.has_prefix(text, "右") {
		p.side = .Right
		text = text[len("右"):]
	}

	raw_words: [20]string
	raw_count := split_words(text, raw_words[:])

	// First pass: lowercase into storage and expand merged compounds & fore+arm.
	raw_lower: [24]string
	raw_n := 0
	used := 0
	push_tok :: proc(dst_toks: []string, dst_n: ^int, buf: []byte, buf_used: ^int, src_tok: string) {
		if dst_n^ >= len(dst_toks) || len(src_tok) == 0 {
			return
		}
		dst_toks[dst_n^] = lower_into(buf, buf_used, src_tok)
		dst_n^ += 1
	}

	has_foot_or_toe := false
	for rw in raw_words[:raw_count] {
		if equal_fold(rw, "foot") || equal_fold(rw, "toe") || equal_fold(rw, "toes") {
			has_foot_or_toe = true
			break
		}
	}

	for idx := 0; idx < raw_count; idx += 1 {
		w := raw_words[idx]
		// Merge separated "Fore" + "Arm" (e.g. LForeArm -> L, Fore, Arm) into "forearm"
		// so "fore" is never mistaken for quadruped "front".
		if idx + 1 < raw_count && equal_fold(w, "fore") && equal_fold(raw_words[idx + 1], "arm") {
			push_tok(raw_lower[:], &raw_n, storage, &used, "forearm")
			idx += 1
			continue
		}
		// Merge "Ball" + "Joint" (mechanical ball joint) unless qualified by foot/toe.
		if !has_foot_or_toe && idx + 1 < raw_count && equal_fold(w, "ball") && equal_fold(raw_words[idx + 1], "joint") {
			push_tok(raw_lower[:], &raw_n, storage, &used, "balljoint")
			idx += 1
			continue
		}
		lw := lower_into(storage, &used, w)
		expanded := expand_compound_token(lw)
		if expanded.b != "" {
			if raw_n < len(raw_lower) {
				raw_lower[raw_n] = expanded.a
				raw_n += 1
			}
			if raw_n < len(raw_lower) {
				raw_lower[raw_n] = expanded.b
				raw_n += 1
			}
		} else if expanded.a != "" {
			if raw_n < len(raw_lower) {
				raw_lower[raw_n] = expanded.a
				raw_n += 1
			}
		}
	}

	// Scan context across tokens before deciding ambiguous single-letter f/b/h/m/x.
	p.has_avg = has_tok(raw_lower[:raw_n], "avg")
	for tok in raw_lower[:raw_n] {
		if is_quad_noun(tok) {
			p.has_quad_noun = true
			p.has_limb_noun = true
		} else if is_limb_noun(tok) {
			p.has_limb_noun = true
		}
		if is_creature_qual(tok) {
			p.has_creature_qual = true
		}
		if is_tip_anatomy_tok(tok) {
			p.has_tip_anatomy = true
		}
	}

	has_pos_mod := false
	for tok in raw_lower[:raw_n] {
		switch tok {
		case "front", "fore", "anterior", "hind", "rear", "posterior", "back", "mid",
		     "fl", "fr", "rf", "bl", "br", "hl", "hr", "rl", "rr", "ml", "mr", "lb", "rb", "lh", "rh":
			has_pos_mod = true
		}
	}

	// Check if "leg" has an adjacent number (multiped leg_01_L / leg_01_knee_L).
	if !has_pos_mod {
		for tok, idx in raw_lower[:raw_n] {
			if tok != "leg" {
				continue
			}
			if idx + 1 < raw_n {
				next := raw_lower[idx + 1]
				if is_number(next) {
					p.leg_pair = parse_small(next)
					break
				}
				if is_side_only_tok(next) && idx + 2 < raw_n && is_number(raw_lower[idx + 2]) {
					p.leg_pair = parse_small(raw_lower[idx + 2])
					break
				}
			}
			if idx > 0 && is_number(raw_lower[idx - 1]) && (idx < 2 || !is_creature_noise(raw_lower[idx - 2])) {
				p.leg_pair = parse_small(raw_lower[idx - 1])
				break
			}
		}
	}

	// Second pass: interpret noise, sides, positions, helpers, and segment numbers.
	after_noise := false
	pair_consumed := false
	has_serial_noun := false
	seen_body_tok := false

	for idx := 0; idx < raw_n; idx += 1 {
		tok := raw_lower[idx]
		if is_number(tok) {
			if after_noise {
				after_noise = false
				continue
			}
			val := parse_small(tok)
			if p.pos == .None && p.leg_pair > 0 && !pair_consumed && val == p.leg_pair {
				pair_consumed = true
				continue
			}
			if !p.has_seg {
				p.seg_num = val
				p.has_seg = true
			}
			continue
		}
		after_noise = false

		// Serial letter suffix (_A.._E) after a chain noun when at end or before side
		// (must precede single-letter "b"/"c" noise & back checks).
		if len(tok) == 1 && has_serial_noun && !p.has_seg && (tok[0] >= 'a' && tok[0] <= 'e') &&
		   (idx == raw_n - 1 || is_side_only_tok(raw_lower[idx + 1])) {
			p.seg_num = int(tok[0] - 'a') + 1
			p.has_seg = true
			continue
		}

		// Compound side + position abbreviations.
		switch tok {
		case "l", "left", "lf", "lft", "lt":
			p.side = .Left
			continue
		case "r", "right", "rt", "rgt":
			p.side = .Right
			continue
		case "fl":
			p.side = .Left
			p.pos = .Front
			continue
		case "fr", "rf":
			p.side = .Right
			p.pos = .Front
			continue
		case "bl", "hl", "rl", "lb", "lh":
			p.side = .Left
			p.pos = .Back
			continue
		case "br", "hr", "rr", "rb", "rh":
			p.side = .Right
			p.pos = .Back
			continue
		case "ml":
			p.side = .Left
			p.pos = .Mid
			continue
		case "mr":
			p.side = .Right
			p.pos = .Mid
			continue
		}

		// Single-letter front/back/hind/mid qualifiers vs rig prefix noise.
		if tok == "f" {
			if !p.has_avg && p.has_limb_noun {
				p.pos = .Front
			} else {
				after_noise = true
			}
			continue
		}
		if tok == "b" {
			leading_bone_pfx := idx == 0 && idx + 1 < raw_n && is_side_only_tok(raw_lower[idx + 1]) &&
			                    !has_any_tok(raw_lower[:raw_n], {"paw", "hoof", "hock", "pastern", "fetlock", "cannon", "wing", "flipper"})
			if !p.has_avg && p.has_quad_noun && !leading_bone_pfx {
				p.pos = .Back
			} else {
				after_noise = true
			}
			continue
		}
		if tok == "h" && !p.has_avg && p.has_quad_noun {
			p.pos = .Back
			continue
		}
		if tok == "m" {
			if !p.has_avg && p.has_quad_noun && idx < raw_n - 1 {
				p.pos = .Mid
			} else {
				after_noise = true
			}
			continue
		}

		// Full position words.
		switch tok {
		case "front", "fore", "anterior":
			p.pos = .Front
			continue
		case "hind", "rear", "posterior":
			p.pos = .Back
			continue
		case "back":
			if p.has_limb_noun {
				p.pos = .Back
				continue
			}
		case "mid":
			if p.has_limb_noun && idx + 1 < raw_n &&
			   (is_limb_noun(raw_lower[idx + 1]) || (idx + 2 < raw_n && is_side_only_tok(raw_lower[idx + 1]) && is_limb_noun(raw_lower[idx + 2]))) {
				p.pos = .Mid
				continue
			}
		}

		if is_creature_noise(tok) {
			after_noise = !seen_body_tok && is_numbered_prefix_noise(tok)
			continue
		}

		// Helper checks.
		if tok == "elbow" || tok == "knee" {
			p.has_elbow_knee = true
			if !p.has_creature_qual && p.leg_pair == 0 {
				p.has_helper = true
			}
		} else if tok == "tip" {
			if !p.has_tip_anatomy {
				p.has_other_helper = true
				p.has_helper = true
			}
		} else if is_creature_helper(tok) {
			p.has_other_helper = true
			p.has_helper = true
		}

		if is_serial_chain_noun(tok) {
			has_serial_noun = true
		}
		seen_body_tok = true

		if p.token_count < len(p.tokens) {
			p.tokens[p.token_count] = tok
			p.token_count += 1
		}
	}

	if p.pos != .None {
		p.has_creature_qual = true
	}
	return
}

// Whether a bone's name triggers helper ONLY via "elbow" or "knee" (used by
// analyze to keep non-leaf elbow/knee joints like SMPL/Advanced Skeleton).
@(private)
is_elbow_knee_only_helper :: proc(full: string) -> bool {
	buf: [192]byte
	p := parse_creature_name(full, buf[:])
	return p.has_elbow_knee && !p.has_other_helper
}

@(private)
lower_into :: proc(storage: []byte, used: ^int, s: string) -> string {
	start := used^
	for c in transmute([]byte)s {
		if used^ < len(storage) {
			storage[used^] = c >= 'A' && c <= 'Z' ? c + 32 : c
			used^ += 1
		}
	}
	return string(storage[start:used^])
}

@(private)
Compound_Pair :: struct {
	a, b: string,
}

@(private)
expand_compound_token :: proc(w: string) -> Compound_Pair {
	switch w {
	case "foreleg", "forelegs", "frontleg", "frontlegs":
		return {"front", "leg"}
	case "forepaw", "frontpaw":
		return {"front", "paw"}
	case "forehoof", "fronthoof":
		return {"front", "hoof"}
	case "forefoot", "frontfoot":
		return {"front", "foot"}
	case "forewing", "frontwing":
		return {"front", "wing"}
	case "hindleg", "hindlegs", "backleg", "backlegs", "rearleg", "rearlegs":
		return {"hind", "leg"}
	case "hindpaw", "backpaw", "rearpaw":
		return {"hind", "paw"}
	case "hindhoof", "backhoof", "rearhoof":
		return {"hind", "hoof"}
	case "hindfoot", "backfoot", "rearfoot":
		return {"hind", "foot"}
	case "hindwing", "backwing":
		return {"hind", "wing"}
	case "hindquarter", "hindquarters":
		return {"hind", "thigh"}
	case "midleg", "midlegs", "middleleg":
		return {"mid", "leg"}
	case "midwing", "middlewing":
		return {"mid", "wing"}
	case "wingtip":
		return {"wing", "tip"}
	case "tailtip":
		return {"tail", "tip"}
	case "antennatip":
		return {"antenna", "tip"}
	case "antennamid":
		return {"antenna", "mid"}
	case "toebase", "toeball":
		return {"toe", ""}
	case "upperarm", "armupper", "uparm":
		return {"upper", "arm"}
	case "lowerarm", "armlower", "lowarm", "forarm":
		return {"forearm", ""}
	case "upperleg", "legupper", "upleg":
		return {"thigh", ""}
	case "lowerleg", "leglower", "lowleg", "downleg":
		return {"calf", ""}
	case "upperchest", "chestupper":
		return {"upper", "chest"}
	case "lowerchest", "chestlower":
		return {"chest", ""}
	case "upperback":
		return {"chest", ""}
	case "lowerback":
		return {"spine", ""}
	case "abdomenupper":
		return {"upper", "abdomen"}
	case "abdomenlower":
		return {"abdomen", ""}
	case "necklower", "neckupper":
		return {"neck", ""}
	case "pectoralfin":
		return {"pectoral", "fin"}
	case "pelvicfin", "ventralfin":
		return {"pelvic", "fin"}
	case "dorsalfin":
		return {"dorsal", "fin"}
	case "caudalfin", "tailfin":
		return {"caudal", "fin"}
	case "analfin":
		return {"anal", "fin"}
	case "adiposefin":
		return {"adipose", "fin"}
	case "collarbone", "shoulderblade", "wishbone":
		return {"clavicle", ""}
	case "backbone":
		return {"spine", ""}
	case "breastbone":
		return {"chest", ""}
	case "tailbone":
		return {"tail", ""}
	case "shinbone":
		return {"calf", ""}
	case "thighbone":
		return {"thigh", ""}
	case "jawbone":
		return {"jaw", ""}
	case "upperjaw":
		return {"upper", "jaw"}
	case "lowerjaw":
		return {"jaw", ""}
	case "shldr":
		return {"shoulder", ""}
	case "wingfeather":
		return {"wing", "feather"}
	case "tailfeather":
		return {"tail", "feather"}
	case "winghand":
		return {"wing", "hand"}
	case "wingthumb":
		return {"wing", "thumb"}
	case "wingindex":
		return {"wing", "index"}
	case "wingmiddle":
		return {"wing", "middle"}
	case "wingring":
		return {"wing", "ring"}
	case "wingpinky":
		return {"wing", "pinky"}
	case "wingelbow":
		return {"wing", "elbow"}
	case "wingwrist":
		return {"wing", "wrist"}
	case "wingarm":
		return {"wing", "arm"}
	case "wingclavicle", "wingshoulder":
		return {"wing", "clavicle"}
	case "littletoe":
		return {"toe", ""}
	case "bigtoe":
		return {"toe", ""}
	case "hindthumb":
		return {"toe", ""}
	case "handthumb":
		return {"thumb", ""}
	case "handindex":
		return {"index", ""}
	case "handmiddle":
		return {"middle", ""}
	case "handring":
		return {"ring", ""}
	case "handpinky":
		return {"pinky", ""}
	case "thumbfinger":
		return {"thumb", ""}
	case "indexfinger":
		return {"index", ""}
	case "middlefinger":
		return {"middle", ""}
	case "ringfinger":
		return {"ring", ""}
	case "pinkyfinger", "littlefinger":
		return {"pinky", ""}
	}
	return {w, ""}
}

@(private)
is_numbered_prefix_noise :: proc(tok: string) -> bool {
	switch tok {
	case "mixamorig", "valve", "valvebiped", "biped", "bip", "catrig", "character", "char",
	     "rig", "skel", "skeleton", "armature", "j", "cc", "jnt", "sk", "avg":
		return true
	}
	return false
}

@(private)
is_creature_noise :: proc(tok: string) -> bool {
	if is_numbered_prefix_noise(tok) {
		return true
	}
	switch tok {
	case "def", "deform", "base", "bone", "joint", "c", "x",
	     "stretch", "bend", "skin", "skn", "bind":
		return true
	}
	return false
}

@(private)
is_creature_helper :: proc(tok: string) -> bool {
	switch tok {
	case "twist", "tw", "roll", "helper", "hlp", "ik", "fk", "target", "tgt", "pole",
	     "nub", "end", "top", "attach", "attachment", "hold", "ikrule", "aim", "matrix",
	     "corrective", "corr", "psd", "rbf", "jiggle", "dyn", "spring", "phys", "physics",
	     "ragdoll", "prop", "weapon", "item", "equip", "ctrl", "ctl", "control", "drv", "driver",
	     "mch", "org", "wgt", "widget", "null", "locator", "loc", "upv", "upvector", "pv",
	     "effector", "eff", "constraint", "cns", "offset", "off", "space", "pivot", "gimbal",
	     "proxy", "dummy", "guide", "marker", "ref", "hit", "hitbox", "hurtbox", "col",
	     "collider", "collision", "socket", "mount", "holster", "grip", "camera", "cam",
	     "glute", "pec", "pecs":
		return true
	}
	return false
}

@(private)
is_rejected_non_body :: proc(tokens: []string) -> bool {
	for tok in tokens {
		switch tok {
		// Hair, clothing, armor, accessories
		case "hair", "mane", "bang", "bangs", "fringe", "braid", "ponytail", "twintail", "pigtail",
		     "ahoge", "whisker", "whiskers", "fur", "skirt", "dress", "cape", "cloak", "robe",
		     "cloth", "ribbon", "scarf", "belt", "strap", "pouch", "bag", "quiver", "sheath",
		     "armor", "armour", "pauldron", "breastplate", "chestplate", "shoulderpad", "kneepad",
		     "elbowpad", "legging", "boot", "shoe", "glove", "gauntlet", "bracer", "greave",
		     "sleeve", "buckle", "tassel", "necklace", "choker", "hat", "helmet", "visor",
		     "mask", "glasses", "earring", "earplug", "earphone", "earmuff", "headset",
		     "headphone", "headband", "keyring", "ringmail", "detail", "retail", "cocktail",
		     "middleman":
			return true
		// Facial details (distinct from jaw/snout/beak/tongue/ear)
		case "eye", "eyeball", "eyelid", "eyelash", "eyebrow", "brow", "pupil", "iris",
		     "cornea", "tear", "cheek", "nose", "nostril", "lip", "lips", "teeth", "tooth",
		     "gum", "gums", "chin", "forehead", "temple", "balljoint", "meatball", "cannonball",
		     "bust":
			return true
		// Generic/procedural rig roots & branches
		case "root", "origin", "main", "master", "world", "scene", "branch", "extra", "xtra", "aux":
			return true
		}
	}
	return false
}

@(private)
is_quad_noun :: proc(tok: string) -> bool {
	switch tok {
	case "leg", "legs", "paw", "hoof", "foot", "feet", "thigh", "femur", "calf", "shin",
	     "tibia", "fibula", "hock", "tarsus", "metatarsus", "carpus", "metacarpus", "cannon",
	     "pastern", "fetlock", "toe", "toes", "claw", "talon", "dewclaw", "wing", "pinion",
	     "elytra", "elytron", "fin", "flipper", "knee", "stifle", "patella", "ankle":
		return true
	}
	return false
}

@(private)
is_limb_noun :: proc(tok: string) -> bool {
	if is_quad_noun(tok) {
		return true
	}
	switch tok {
	case "arm", "forearm", "upperarm", "lowerarm", "hand", "wrist", "palm", "elbow",
	     "clavicle", "scapula", "shoulder", "collar", "humerus", "radius", "ulna":
		return true
	}
	return false
}

@(private)
is_creature_qual :: proc(tok: string) -> bool {
	switch tok {
	case "front", "fore", "hind", "back", "rear", "mid", "anterior", "posterior",
	     "fl", "fr", "bl", "br", "hl", "hr", "rl", "rr", "ml", "mr", "rf", "lb", "rb", "lh", "rh",
	     "wing", "pinion", "elytra", "elytron":
		return true
	}
	return false
}

@(private)
is_tip_anatomy_tok :: proc(tok: string) -> bool {
	switch tok {
	case "wing", "tail", "antenna", "antennae", "feeler", "ear", "pinna", "fin", "flipper",
	     "tentacle", "tendril", "tongue", "horn", "antler":
		return true
	}
	return false
}

@(private)
is_serial_chain_noun :: proc(tok: string) -> bool {
	switch tok {
	case "spine", "neck", "tail", "wing", "tentacle", "tendril", "antenna", "antennae",
	     "feeler", "tongue", "abdomen", "thorax", "ear", "horn", "antler", "fin",
	     "thumb", "index", "middle", "ring", "pinky", "pinkie", "finger", "toe", "toes":
		return true
	}
	return false
}

@(private)
is_side_only_tok :: proc(tok: string) -> bool {
	switch tok {
	case "l", "left", "lf", "lft", "lt", "r", "right", "rt", "rgt":
		return true
	}
	return false
}

@(private)
has_tok :: proc(tokens: []string, target: string) -> bool {
	for tok in tokens {
		if tok == target {
			return true
		}
	}
	return false
}

@(private)
has_any_tok :: proc(tokens: []string, targets: []string) -> bool {
	for tok in tokens {
		for tgt in targets {
			if tok == tgt {
				return true
			}
		}
	}
	return false
}

@(private)
pos_prefix :: proc(pos: Pos_Modifier) -> string {
	switch pos {
	case .Front:
		return "front"
	case .Back:
		return "back"
	case .Mid:
		return "mid"
	case .None:
	}
	return ""
}

@(private)
format_key :: proc(allocator: type_of(context.allocator), pfx, noun, sub: string, has_num: bool, num: int, side: Side) -> string {
	buf: [96]byte
	n := 0
	if pfx != "" {
		n = buf_write(buf[:], n, pfx)
	}
	if noun != "" {
		if n > 0 {
			n = buf_write_byte(buf[:], n, '_')
		}
		n = buf_write(buf[:], n, noun)
	}
	if sub != "" {
		if n > 0 {
			n = buf_write_byte(buf[:], n, '_')
		}
		n = buf_write(buf[:], n, sub)
	}
	if has_num {
		n = buf_write_byte(buf[:], n, '_')
		n = buf_write_uint(buf[:], n, num)
	}
	switch side {
	case .Left:
		n = buf_write(buf[:], n, "_l")
	case .Right:
		n = buf_write(buf[:], n, "_r")
	case .None:
	}
	return strings.clone(string(buf[:n]), allocator)
}

@(private)
format_multiped_key :: proc(allocator: type_of(context.allocator), pair: int, sub: string, has_num: bool, num: int, side: Side) -> string {
	buf: [96]byte
	n := 0
	n = buf_write(buf[:], n, "leg_")
	n = buf_write_uint(buf[:], n, pair)
	if sub != "" {
		n = buf_write_byte(buf[:], n, '_')
		n = buf_write(buf[:], n, sub)
	}
	if has_num {
		n = buf_write_byte(buf[:], n, '_')
		n = buf_write_uint(buf[:], n, num)
	}
	switch side {
	case .Left:
		n = buf_write(buf[:], n, "_l")
	case .Right:
		n = buf_write(buf[:], n, "_r")
	case .None:
	}
	return strings.clone(string(buf[:n]), allocator)
}

@(private)
buf_write :: proc(buf: []byte, at: int, s: string) -> int {
	k := min(len(s), len(buf) - at)
	if k > 0 {
		copy(buf[at:at + k], s[:k])
	}
	return at + k
}

@(private)
buf_write_byte :: proc(buf: []byte, at: int, b: byte) -> int {
	if at < len(buf) {
		buf[at] = b
		return at + 1
	}
	return at
}

@(private)
buf_write_uint :: proc(buf: []byte, at: int, v: int) -> int {
	if v < 0 {
		return at
	}
	if v == 0 {
		return buf_write_byte(buf, at, '0')
	}
	tmp: [20]byte
	t := len(tmp)
	cur := v
	for cur > 0 {
		t -= 1
		tmp[t] = byte('0' + cur % 10)
		cur /= 10
	}
	return buf_write(buf, at, string(tmp[t:]))
}
